import CloudKit
import AVFoundation
import Speech
import ViewerCore
import XCTest
import SwiftUI
import UIKit
import CHoshiDicts
import CxxStdlib
@testable import Sui_Manga

nonisolated final class PodcastTranscriptPlaybackTests: XCTestCase {
    @MainActor func testWordTapPausesAndOpensReaderDictionaryWithSentenceContext() async {
        var result = LookupResult()
        result.matched = std.string("本")
        var query = "", paused = false
        let lookup = PodcastTranscriptLookup { text, _, _ in
            query = text
            XCTAssertTrue(paused, "Pause before even beginning the lookup.")
            return LookupSnapshot(results: [result], styles: ["fixture": "body{}"])
        }
        let matched = await lookup.select(SelectionData(text: "本を読む", sentence: "本を読む",
            rect: CGRect(x: 12, y: 33, width: 12, height: 20)), line: 2, config: UserConfig(), pause: { paused = true })
        XCTAssertEqual(query, "本を読む")
        XCTAssertEqual(lookup.line, 2)
        XCTAssertEqual(matched, 1)
        XCTAssertEqual(lookup.popups.count, 1)
        XCTAssertEqual(lookup.popups.first?.currentSelection?.sentence, "本を読む")
        XCTAssertEqual(lookup.popups.first?.currentSelection?.rect.origin, CGPoint(x: 12, y: 33))
        XCTAssertEqual(lookup.popups.first?.dictionaryStyles["fixture"], "body{}")
        lookup.dismiss()
        XCTAssertTrue(paused, "Dismissing a card must not restart the recording.")
        XCTAssertTrue(lookup.popups.isEmpty)
    }

    @MainActor func testReplacingWordKeepsItsLineWhileWaitingAndReleasesItOnAMissOrCancellation() async {
        var response: CheckedContinuation<LookupSnapshot, Never>?
        let lookup = PodcastTranscriptLookup { text, _, _ in
            if text == "本" {
                var result = LookupResult()
                result.matched = std.string("本")
                return LookupSnapshot(results: [result], styles: [:])
            }
            return await withCheckedContinuation { response = $0 }
        }
        let config = UserConfig()
        let hit = SelectionData(text: "本", sentence: "本", rect: .zero)
        let miss = SelectionData(text: "？", sentence: "？", rect: .zero)
        for cancel in [false, true] {
            _ = await lookup.select(hit, line: 0, config: config, pause: {})
            XCTAssertEqual(lookup.popups.count, 1)
            let task = Task { await lookup.select(miss, line: 1, config: config, pause: {}) }
            while response == nil { await Task.yield() }
            XCTAssertTrue(lookup.popups.isEmpty)
            XCTAssertEqual(lookup.line, 1, "Follow must stay suspended while the next card loads.")
            if cancel { task.cancel() }
            response?.resume(returning: LookupSnapshot(results: [], styles: [:]))
            response = nil
            _ = await task.value
            XCTAssertNil(lookup.line)
            XCTAssertEqual(lookup.missingWord, !cancel)
        }
    }

    @MainActor func testDismissedLookupCannotReopenAfterItsAsyncResultArrives() async {
        var response: CheckedContinuation<LookupSnapshot, Never>?
        let lookup = PodcastTranscriptLookup { _, _, _ in await withCheckedContinuation { response = $0 } }
        let task = Task { await lookup.select(SelectionData(text: "本", sentence: "本", rect: .zero),
            line: 0, config: UserConfig(), pause: {}) }
        while response == nil { await Task.yield() }
        lookup.dismiss()
        var result = LookupResult(); result.matched = std.string("本")
        response?.resume(returning: LookupSnapshot(results: [result], styles: [:]))
        let matched = await task.value
        XCTAssertNil(matched)
        XCTAssertTrue(lookup.popups.isEmpty)
        XCTAssertFalse(lookup.missingWord)
    }

    @MainActor func testOriginalAndLessonResumeIndependentlyAndTimestampStartsOriginal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = PodcastFiles(root: root)
        let config = HttpSyncConfig(baseURL: "https://fixture.test", token: "fixture")
        let account = PodcastRules.account(baseURL: config.baseURL, token: config.token)
        let id = String(repeating: "a", count: 64)
        let episode = PodcastEpisode(id: id, title: "本を読む", publishedAt: "2026-10-01", status: "ready", lessonDurationSeconds: 60)
        files.validatedAccount = account
        let audio = Self.silentWAV(seconds: 60)
        try audio.write(to: XCTUnwrap(files.audio(account: account, id: id)))
        try audio.write(to: XCTUnwrap(files.originalAudio(account: account, id: id)))
        let transcript = PodcastTranscript(episode: id, duration: 60, lines: [.init(start: 0, end: 20, text: "本を読む", english: "Read a book")])
        try PodcastRules.encoder().encode(transcript).write(to: XCTUnwrap(files.transcript(account: account, id: id)))
        files.savePosition(12, account: account, id: id)
        files.savePosition(24, account: account, id: id, original: true)
        let store = PodcastStore(files: files, configuration: { config })
        let playback = PodcastPlayback(store: store)
        defer { playback.stop() }
        // The open reader already has its validated timeline. Preparing playback
        // must reuse it without reading the duration from disk again.
        playback.prepareOriginal(episode, transcriptDuration: 59.75)
        XCTAssertEqual(playback.duration, 59.75)
        XCTAssertNil(playback.error)
        XCTAssertTrue(playback.original)
        XCTAssertFalse(playback.playing)
        XCTAssertEqual(playback.position, 24)
        playback.playOriginal(episode, from: 30)
        XCTAssertTrue(playback.playing)
        XCTAssertEqual(playback.position, 30)
        playback.pause()
        playback.playOriginal(episode, from: 59.5)
        XCTAssertTrue(playback.playing)
        XCTAssertEqual(playback.position, 59.5, "A timestamp in the final second must not restart the episode.")
        playback.seek(to: 30)
        playback.pause()
        playback.play(episode)
        XCTAssertFalse(playback.original)
        XCTAssertEqual(playback.position, 12)
        XCTAssertEqual(files.position(account: account, id: id, original: true), 30)
        playback.pause()
        playback.prepareOriginal(episode)
        XCTAssertEqual(playback.position, 30)
    }

    // MARK: The reader's own recordings

    private static func characters(_ text: String, from start: Double, step: Double = 0.1) -> [TimedSpeechToken] {
        text.enumerated().map { index, character in
            TimedSpeechToken(text: String(character), start: start + Double(index) * step, end: start + Double(index + 1) * step)
        }
    }

    func testSpeechIsSplitIntoSentencesAndAtPauses() {
        let spoken = Self.characters("こんにちは、皆さん。今日は本を読みます。", from: 0)
        let afterPause = Self.characters("それでは", from: 10)
        let lines = SpeechLineSegmenter.lines(from: spoken + afterPause)
        XCTAssertEqual(lines.map(\.text), ["こんにちは、皆さん。", "今日は本を読みます。", "それでは"])
        XCTAssertEqual(lines[0].start, 0, accuracy: 0.001)
        XCTAssertEqual(lines[0].end, 1.0, accuracy: 0.001)
        XCTAssertEqual(lines[1].start, 1.0, accuracy: 0.001, "A line starts when its first character is spoken.")
        XCTAssertEqual(lines[2].start, 10, accuracy: 0.001)
        XCTAssertNotNil(PodcastTranscript(episode: String(repeating: "a", count: 64), duration: 11, lines: lines)
            .validated(episodeID: String(repeating: "a", count: 64)), "Segmented lines must satisfy the transcript the player reads.")
    }

    func testSpeechKeepsClosingMarksAndWrapsUnpunctuatedRuns() {
        let quoted = SpeechLineSegmenter.lines(from: Self.characters("「行こう。」と言った。", from: 0))
        XCTAssertEqual(quoted.map(\.text), ["「行こう。」", "と言った。"], "A closing bracket stays with the sentence it closes.")
        let doubled = SpeechLineSegmenter.lines(from: Self.characters("本当？！はい。", from: 0))
        XCTAssertEqual(doubled.map(\.text), ["本当？！", "はい。"])
        // A full stop the recogniser reports only after a silence still belongs to the sentence before it.
        let late = Self.characters("読みます", from: 0) + [TimedSpeechToken(text: "。", start: 5, end: 5.1)]
        XCTAssertEqual(SpeechLineSegmenter.lines(from: late).map(\.text), ["読みます。"])
        let run = String(repeating: "あ", count: SpeechLineSegmenter.softCharacterLimit) + "、" + String(repeating: "い", count: 10)
        XCTAssertEqual(SpeechLineSegmenter.lines(from: Self.characters(run, from: 0, step: 0.01)).count, 2, "A long run wraps at a comma.")
        let endless = String(repeating: "う", count: SpeechLineSegmenter.hardCharacterLimit * 2 + 5)
        let wrapped = SpeechLineSegmenter.lines(from: Self.characters(endless, from: 0, step: 0.01))
        XCTAssertEqual(wrapped.map(\.text.count), [SpeechLineSegmenter.hardCharacterLimit, SpeechLineSegmenter.hardCharacterLimit, 5])
        XCTAssertTrue(SpeechLineSegmenter.lines(from: [TimedSpeechToken(text: "あ", start: .nan, end: 1)]).isEmpty)
    }

    func testVideoSpeechBreaksAtCommaAndKeepsClosingMarksTogether() {
        let first = "「明日の朝はいつもより早く起きて、"
        let last = "遠くの町までみんなで一緒に出かけてみよう。」"
        let tokens = Self.characters(first + last, from: 13)
        XCTAssertEqual(SpeechLineSegmenter.lines(from: tokens).map(\.text), [first + last])
        let video = SpeechLineSegmenter.videoLines(from: tokens)
        XCTAssertEqual(video.map(\.text), [first, last])
        XCTAssertEqual(video.first?.end, tokens[first.count - 1].end)
        XCTAssertEqual(video.last?.start, tokens[first.count].start)
    }

    func testVideoSpeechSplitsSlowSpeechAtPauseWithoutSplittingTimedRuns() {
        let tokens = [TimedSpeechToken(text: "今度の", start: 0, end: 1.1),
                      TimedSpeechToken(text: "日曜日に", start: 1.1, end: 3.3),
                      TimedSpeechToken(text: "みんなで", start: 3.8, end: 5.1),
                      TimedSpeechToken(text: "会いましょう。", start: 5.1, end: 7.9)]
        let video = SpeechLineSegmenter.videoLines(from: tokens)
        XCTAssertEqual(video.map(\.text), ["今度の日曜日に", "みんなで会いましょう。"])
        XCTAssertEqual(video.map(\.start), [0, 3.8])
        XCTAssertEqual(video.map(\.end), [3.3, 7.9])
        XCTAssertEqual(SpeechLineSegmenter.lines(from: tokens).count, 1)
    }

    func testVideoSpeechWrapsVeryLongRunsWithoutLosingTextOrLeavingTinyTails() {
        for length in [36, 37, 38, 76, 91, 181] {
            let text = String(repeating: "あ", count: length)
            let tokens = Self.characters(text, from: 20)
            let video = SpeechLineSegmenter.videoLines(from: tokens)
            XCTAssertEqual(video.map(\.text).joined(), text)
            XCTAssertTrue(video.allSatisfy { (6...36).contains($0.text.count) })
            XCTAssertEqual(video.first?.start, tokens.first?.start)
            XCTAssertEqual(video.last?.end, tokens.last?.end)
            if length == 36 { XCTAssertEqual(video.count, 1) }
        }
    }

    func testVideoSpeechBreakCannotOverlapAnEarlierLongRun() {
        let tokens = [TimedSpeechToken(text: "今度の", start: 0, end: 4.5),
                      TimedSpeechToken(text: "日曜日は、", start: 1, end: 3),
                      TimedSpeechToken(text: "みんなで", start: 4, end: 5),
                      TimedSpeechToken(text: "会いましょう。", start: 5, end: 8)]
        let lines = SpeechLineSegmenter.videoLines(from: tokens)
        XCTAssertEqual(lines.map(\.text).joined(), tokens.map(\.text).joined())
        XCTAssertEqual(lines.map(\.start), [0, 5])
        XCTAssertEqual(lines.map(\.end), [5, 8])
    }

    func testVideoSpeechDelayPreservesShortRepliesAndTheEndOfTheMovie() {
        let original: [PodcastTranscriptLine] = [
            .init(start: 0, end: 2, text: "最初です。"),
            .init(start: 4, end: 6, text: "次です。"),
            .init(start: 6, end: 6.3, text: "はい。"),
            .init(start: 8, end: 10, text: "最後です。")
        ]
        let result = VideoSpeechRefinement.timed(original, duration: 10)
        XCTAssertEqual(result.map(\.text), original.map(\.text))
        XCTAssertEqual(result[0].start, 0.30, accuracy: 0.001)
        XCTAssertEqual(result[1].end, result[2].start, accuracy: 0.001)
        XCTAssertLessThan(result[2].start, original[2].end)
        XCTAssertEqual(result.last, original.last)
        for (before, after) in zip(original, result) {
            XCTAssertEqual(before.end - before.start, after.end - after.start, accuracy: 0.001)
        }
    }

    func testVideoSpeechOnlyRetriesBoundedAudibleGapsInTheMiddle() {
        let lines = (0...30).map { index in
            let start = Double(index) * 10
            return PodcastTranscriptLine(start: start, end: start + 2, text: "字幕")
        }
        let speech = SpeechTranscription(lines: lines, duration: 320)
        XCTAssertTrue(VideoSpeechRefinement.gaps(in: speech, audible: []).isEmpty)
        XCTAssertTrue(VideoSpeechRefinement.gaps(in: speech, audible: [2, 5, 10]).isEmpty)
        let busy = Set(0...320)
        let gaps = VideoSpeechRefinement.gaps(in: speech, audible: busy)
        XCTAssertFalse(gaps.isEmpty)
        XCTAssertLessThanOrEqual(gaps.count, 6)
        XCTAssertLessThanOrEqual(gaps.reduce(0.0) { $0 + $1.window.upperBound - $1.window.lowerBound }, 64)
        let covered = SpeechTranscription(lines: [
            .init(start: 2, end: 19, text: "続きます"), .init(start: 4, end: 5, text: "短い"),
            .init(start: 21, end: 23, text: "次"), .init(start: 70, end: 74, text: "最後")
        ], duration: 300)
        XCTAssertTrue(VideoSpeechRefinement.gaps(in: covered, audible: busy).isEmpty)
    }

    func testVideoSpeechRecoveryRejectsDuplicateAndOverlappingContext() async throws {
        let speech = SpeechTranscription(lines: [
            .init(start: 8, end: 10, text: "おはよう。"), .init(start: 20, end: 22, text: "またね。")
        ], duration: 140)
        let result = try await VideoSpeechRefinement.refine(speech, audible: [12, 13], progress: { _ in }) { window in
            XCTAssertEqual(window, 4..<26)
            return [.init(start: 5, end: 7, text: "前と重なる"), .init(start: 7, end: 8, text: "おはよう！"),
                    .init(start: 7, end: 8, text: "おはよう元気？"),
                    .init(start: 8, end: 10, text: "元気ですか？"), .init(start: 9, end: 11, text: "重なる"),
                    .init(start: 11, end: 12, text: "元気ですか。"), .init(start: 13, end: 14, text: "またね！"),
                    .init(start: 14, end: 15, text: "それじゃまたね！"),
                    .init(start: 15, end: 17, text: "後と重なる"), .init(start: .nan, end: 18, text: "無効")]
        }
        XCTAssertEqual(result.lines.map(\.text), ["おはよう。", "元気ですか？", "またね。"])
        XCTAssertEqual(result.lines[1].start, 12.3, accuracy: 0.001)
        XCTAssertEqual(result.lines[1].end, 14.3, accuracy: 0.001)
    }

    func testVideoSpeechSecondPassFailurePreservesFirstPassButHonorsCancellation() async throws {
        let speech = SpeechTranscription(lines: [
            .init(start: 8, end: 10, text: "前。"), .init(start: 20, end: 22, text: "後。")
        ], duration: 140)
        let result = try await VideoSpeechRefinement.refine(speech, audible: [12, 16], progress: { _ in }) { _ in
            throw SpeechTranscriptionError.noSpeech
        }
        XCTAssertEqual(result.lines.map(\.text), speech.lines.map(\.text))
        do {
            _ = try await VideoSpeechRefinement.refine(speech, audible: [12, 16], progress: { _ in }) { _ in
                throw CancellationError()
            }
            XCTFail("The retry swallowed cancellation")
        } catch is CancellationError {}
    }

    @MainActor func testWelcomeRecordingIsLocalAndStaysDeleted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("Seiun Sample.wav")
        let own = root.appendingPathComponent("My recording.wav")
        try Self.silentWAV(seconds: 1).write(to: own)
        try Data([1]).write(to: source)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("Library"))
        let original = try await library.importAudio(from: own)
        await library.addWelcomeIfNeeded(source)
        XCTAssertEqual(library.episodes, [original], "A failed import must not claim the welcome slot.")
        try Self.silentWAV(seconds: 2).write(to: source)
        async let first: Void = library.addWelcomeIfNeeded(source)
        async let second: Void = library.addWelcomeIfNeeded(source)
        _ = await (first, second)
        XCTAssertEqual(library.episodes.map(\.title), ["Welcome to Seiun", original.title])
        let welcome = try XCTUnwrap(library.episodes.first)
        XCTAssertFalse(library.hasTranscript(welcome.id))
        let relaunched = LocalPodcastLibrary(root: library.root)
        await relaunched.addWelcomeIfNeeded(source)
        XCTAssertEqual(relaunched.episodes.map(\.id), library.episodes.map(\.id))
        XCTAssertNil(relaunched.transcriptData(welcome.id))
        XCTAssertFalse(library.hasTranscript(original.id))
        library.delete(welcome.id)
        let reopened = LocalPodcastLibrary(root: library.root)
        await reopened.addWelcomeIfNeeded(source)
        XCTAssertEqual(reopened.episodes.map(\.id), [original.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))

        let upgrade = LocalPodcastLibrary(root: root.appendingPathComponent("Upgrade"))
        let previous = try await upgrade.importAudio(from: source)
        upgrade.rename(previous.id, to: "My custom title")
        let ownTranscript = PodcastTranscript(episode: previous.id, duration: 2,
            lines: [.init(start: 0, end: 1, text: "私のメモ", english: nil)])
        try upgrade.saveTranscript(ownTranscript, id: previous.id)
        await upgrade.addWelcomeIfNeeded(source)
        XCTAssertEqual(upgrade.transcript(previous.id), ownTranscript)
        XCTAssertEqual(upgrade.episodes.map(\.id), [previous.id])
        XCTAssertEqual(upgrade.episodes.first?.title, "My custom title")
    }

    @MainActor func testWelcomePlaybackNeedsConsentBeforeGeneratingATranscript() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("Seiun Sample.wav")
        try Self.silentWAV(seconds: 5).write(to: source)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("Library"))
        await library.addWelcomeIfNeeded(source)
        let welcome = try XCTUnwrap(library.episodes.first)
        let lines = [PodcastTranscriptLine(start: 0, end: 1, text: "ようこそ！")]
        let queue = LocalPodcastTranscriptions(library: library,
            transcriber: ScriptedTranscriber(outcome: .success(.init(lines: lines, duration: 5))))
        let playback = PodcastPlayback(store: library)
        defer { playback.stop() }
        playback.resumeOriginal(welcome.episode)
        XCTAssertTrue(playback.playing)
        XCTAssertFalse(library.hasTranscript(welcome.id))
        XCTAssertTrue(queue.isIdle)
        queue.startConfirmedRecordings([welcome.id])
        try await settle(queue)
        XCTAssertEqual(library.transcript(welcome.id)?.lines, lines)
        queue.startConfirmedRecordings([welcome.id])
        XCTAssertEqual(queue.completed, 1)
        XCTAssertTrue(queue.isIdle, "A late confirmation must preserve an existing transcript.")
        playback.retitle("Another title")
        XCTAssertEqual(playback.episode?.title, "Another title")
        XCTAssertTrue(playback.playing, "a new title does not interrupt the recording")
    }

    @MainActor func testPausedFractionalTimestampKeepsItsHighlightThroughRapidSeeksAndReopening() async throws {
        // Real samples of this 8 kHz recording that lie between 600 Hz ticks.
        try await checkPausedSeeks(sampleRate: 8_000, starts: [0, 3.002, 12.004])
    }

    @MainActor func testPaused48kHzSampleBoundaryKeepsExactCueUntilPlaybackResumes() async throws {
        // Neither boundary falls on a whole nanosecond. Rounding the first
        // one down by even a fraction of a sample would select the previous line.
        try await checkPausedSeeks(sampleRate: 48_000, starts: [0, 16_000.0 / 48_000, 32_000.0 / 48_000])
    }

    @MainActor private func checkPausedSeeks(sampleRate: Int, starts: [Double]) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("timestamps.wav")
        try Self.silentWAV(seconds: 20, sampleRate: sampleRate).write(to: source)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("library"))
        let added = try await library.importAudio(from: source)
        let transcript = PodcastTranscript(episode: added.id, duration: 20, lines: [
            .init(start: starts[0], end: starts[1], text: "最初"),
            .init(start: starts[1], end: starts[2], text: "次"),
            .init(start: starts[2], end: 20, text: "最後")
        ])
        try library.saveTranscript(transcript, id: added.id)
        let playback = PodcastPlayback(store: library)
        defer { playback.stop() }
        func check(_ index: Int) async throws {
            for _ in 0..<500 where playback.seeking { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(playback.seeking)
            // Let any queued 200 ms time-observer callback arrive after completion.
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertFalse(playback.playing)
            XCTAssertNil(playback.error)
            XCTAssertEqual(playback.position, starts[index])
            XCTAssertEqual(transcript.line(at: playback.position), index)
            XCTAssertEqual(playback.currentStudyCue?.id, transcript.studyCue(index)?.id)
            let saved = library.position(account: LocalPodcastLibrary.deviceAccount, id: added.id, original: true)
            XCTAssertEqual(saved, starts[index])
            XCTAssertEqual(transcript.line(at: saved), index)
        }
        playback.prepareOriginal(added.episode, transcriptDuration: transcript.duration)
        playback.setStudyTranscript(transcript)
        for index in [2, 1] {
            for _ in 0..<6 {
                playback.seek(to: starts[2])
                playback.seek(to: starts[0])
            }
            playback.seek(to: starts[index])
            try await check(index)
        }
        playback.stop()
        playback.prepareOriginal(added.episode, transcriptDuration: transcript.duration)
        playback.setStudyTranscript(transcript)
        try await check(1)
        playback.toggle()
        for _ in 0..<500 where playback.position < starts[1] + 0.4 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(playback.error)
        XCTAssertGreaterThanOrEqual(playback.position, starts[1] + 0.4)
        XCTAssertEqual(transcript.line(at: playback.position), transcript.line(at: starts[1] + 0.4))
    }

    @MainActor func testPausedScrubToEndRestartsRecordingOnFirstPlayPress() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("replay.wav")
        try Self.silentWAV(seconds: 20).write(to: source)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("library"))
        let added = try await library.importAudio(from: source)
        let playback = PodcastPlayback(store: library)
        defer { playback.stop() }
        playback.prepareOriginal(added.episode, transcriptDuration: 20)
        // Also press Play before the end seek has completed.
        for waitForSeek in [true, false] {
            playback.seek(to: 20)
            if waitForSeek {
                for _ in 0..<500 where playback.seeking { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertFalse(playback.seeking)
            }
            XCTAssertFalse(playback.playing)
            XCTAssertEqual(playback.position, 20, accuracy: 0.01)
            playback.toggle()
            XCTAssertEqual(playback.position, 0, accuracy: 0.01)
            for _ in 0..<500 where playback.position < 0.2 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(playback.error)
            XCTAssertTrue(playback.playing)
            XCTAssertTrue(playback.audioIsAdvancing)
            XCTAssertGreaterThanOrEqual(playback.position, 0.2)
            XCTAssertLessThan(playback.position, 5)
            playback.pause()
        }
    }

    @MainActor func testFinishedRecordingKeepsTheLastLineAndBackSkipButResumesFromZero() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("episode.wav")
        try Self.silentWAV(seconds: 30).write(to: source)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("library"))
        let added = try await library.importAudio(from: source)
        let transcript = PodcastTranscript(episode: added.id, duration: 30, lines: [
            .init(start: 0, end: 5, text: "最初", english: nil),
            .init(start: 27, end: 30, text: "最後", english: nil)
        ])
        try library.saveTranscript(transcript, id: added.id)
        let playback = PodcastPlayback(store: library)
        defer { playback.stop() }
        playback.playOriginal(added.episode, from: 29.5)
        for _ in 0..<500 where playback.playing { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(playback.playing)
        XCTAssertNil(playback.error)
        XCTAssertEqual(playback.position, 30, accuracy: 0.1)
        XCTAssertEqual(transcript.line(at: playback.position), 1)
        playback.pause()
        XCTAssertEqual(library.position(account: LocalPodcastLibrary.deviceAccount, id: added.id, original: true), 0)
        playback.seek(to: playback.position - 15)
        XCTAssertEqual(playback.position, 15, accuracy: 0.1)
        XCTAssertEqual(library.position(account: LocalPodcastLibrary.deviceAccount, id: added.id, original: true), 15, accuracy: 0.1)
    }

    @MainActor func testImportedRecordingPersistsPlaysResumesAndDeletes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("incoming/第一話 朝の散歩.wav")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.silentWAV(seconds: 60).write(to: source)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("library"))

        let added = try await library.importAudio(from: source)
        XCTAssertEqual(added.title, "第一話 朝の散歩")
        XCTAssertEqual(added.durationSeconds, 60, accuracy: 0.5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "Importing copies; the reader's file stays.")
        XCTAssertTrue(library.hasMedia(added.id, original: true))
        XCTAssertFalse(library.hasTranscript(added.id))

        let transcript = PodcastTranscript(episode: added.id, duration: 60, lines: [.init(start: 0, end: 20, text: "朝の散歩", english: nil)])
        try library.saveTranscript(transcript, id: added.id)
        library.rename(added.id, to: "  朝の散歩  ")
        let reopened = LocalPodcastLibrary(root: library.root)
        XCTAssertEqual(reopened.episodes.map(\.title), ["朝の散歩"])
        XCTAssertEqual(reopened.transcript(added.id), transcript)

        let playback = PodcastPlayback(store: reopened)
        defer { playback.stop() }
        let episode = try XCTUnwrap(reopened.episodes.first).episode
        playback.playOriginal(episode, from: 30)
        XCTAssertNil(playback.error)
        XCTAssertTrue(playback.playing)
        XCTAssertEqual(playback.position, 30)
        playback.stop()
        playback.resumeOriginal(episode)
        XCTAssertTrue(playback.playing)
        XCTAssertEqual(playback.position, 30, "A recording continues from where it stopped.")
        playback.stop()

        reopened.delete(added.id)
        XCTAssertTrue(reopened.episodes.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reopened.root.appendingPathComponent(added.id).path))
        XCTAssertEqual(reopened.position(account: LocalPodcastLibrary.deviceAccount, id: added.id, original: true), 0)
        playback.prepareOriginal(episode)
        XCTAssertNotNil(playback.error, "A deleted recording reports that it is gone instead of playing nothing.")

        let notes = root.appendingPathComponent("incoming/notes.txt")
        try Data("text".utf8).write(to: notes)
        do { _ = try await reopened.importAudio(from: notes); XCTFail("A text file is not a recording.") }
        catch { XCTAssertEqual(error as? LocalPodcastError, .notAudio) }
        let broken = root.appendingPathComponent("incoming/broken.mp3")
        try Data("not audio".utf8).write(to: broken)
        do { _ = try await reopened.importAudio(from: broken); XCTFail("Unplayable bytes are not a recording.") }
        catch { XCTAssertEqual(error as? LocalPodcastError, .notAudio) }
        XCTAssertTrue(reopened.episodes.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: reopened.root.path).allSatisfy { $0.hasSuffix(".json") },
                      "A rejected file leaves no recording folder behind.")
    }

    private struct ScriptedTranscriber: PodcastTranscribing {
        var isSupported = true
        var installed = true
        var outcome: Result<SpeechTranscription, SpeechTranscriptionError>?
        func isModelInstalled() async -> Bool { installed }
        func transcribe(audio: URL, progress: @escaping @Sendable (SpeechTranscriptionStage) -> Void) async throws -> SpeechTranscription {
            progress(.transcribing(0.5))
            guard let outcome else { try await Task.sleep(for: .seconds(600)); throw CancellationError() }
            return try outcome.get()
        }
    }

    @MainActor private func settle(_ queue: LocalPodcastTranscriptions) async throws {
        for _ in 0..<500 where !queue.isIdle { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(queue.isIdle, "The transcription queue did not finish.")
    }

    @MainActor func testTranscriptionQueueSavesTranscriptsReportsFailuresAndCancels() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("episode.wav")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Self.silentWAV(seconds: 5).write(to: source)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("library"))
        let first = try await library.importAudio(from: source), second = try await library.importAudio(from: source)
        XCTAssertNotEqual(first.id, second.id, "The same file added twice is two recordings.")
        let lines = [PodcastTranscriptLine(start: 0, end: 2, text: "おはよう。", english: nil)]

        let working = LocalPodcastTranscriptions(library: library, transcriber: ScriptedTranscriber(outcome: .success(.init(lines: lines, duration: 5))))
        working.start(first.id); working.start(first.id); working.start(second.id)
        XCTAssertTrue(working.isBusy(first.id)); XCTAssertEqual(working.states[second.id], .waiting)
        try await settle(working)
        XCTAssertEqual(working.completed, 2, "A repeated request does not transcribe twice.")
        XCTAssertEqual(library.transcript(first.id)?.lines, lines)
        XCTAssertEqual(library.transcript(second.id)?.lines, lines)
        XCTAssertTrue(working.states.isEmpty)

        library.removeTranscript(first.id)
        let failing = LocalPodcastTranscriptions(library: library, transcriber: ScriptedTranscriber(outcome: .failure(.noSpeech)))
        failing.start(first.id)
        try await settle(failing)
        XCTAssertEqual(failing.states[first.id], .failed("No speech was recognized in this recording."))
        XCTAssertFalse(library.hasTranscript(first.id))
        failing.start(first.id)
        XCTAssertTrue(failing.isBusy(first.id), "A failed recording can be tried again.")
        try await settle(failing)

        let stalled = LocalPodcastTranscriptions(library: library, transcriber: ScriptedTranscriber(outcome: nil))
        stalled.start(first.id)
        try await Task.sleep(for: .milliseconds(50))
        stalled.cancel(first.id)
        try await settle(stalled)
        XCTAssertNil(stalled.states[first.id])
        XCTAssertFalse(library.hasTranscript(first.id), "A cancelled transcription saves nothing.")

        let needsDownload = LocalPodcastTranscriptions(library: library, transcriber: ScriptedTranscriber(installed: false, outcome: .success(.init(lines: lines, duration: 5))))
        XCTAssertTrue(needsDownload.isIdle, "Importing does not itself give consent to transcribe.")
        needsDownload.startConfirmedRecordings([first.id, second.id])
        try await settle(needsDownload)
        XCTAssertEqual(needsDownload.completed, 1, "Only the newly confirmed recording without a transcript should run.")
        XCTAssertEqual(library.transcript(first.id)?.lines, lines)
        XCTAssertEqual(library.transcript(second.id)?.lines, lines)
        let unsupported = LocalPodcastTranscriptions(library: library, transcriber: ScriptedTranscriber(isSupported: false, outcome: nil))
        unsupported.start(first.id)
        XCTAssertTrue(unsupported.isIdle)
    }

    @MainActor func testRetranscriptionPreservesReadableCopyUntilReplacementSucceeds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("episode.wav")
        try Self.silentWAV(seconds: 5).write(to: source)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("library"))
        let episode = try await library.importAudio(from: source)
        let id = episode.id
        func transcript(_ text: String) -> PodcastTranscript {
            PodcastTranscript(episode: id, duration: 5, lines: [.init(start: 0, end: 2, text: text, english: nil)])
        }
        let original = transcript("おはよう。")
        try library.saveTranscript(original, id: id)
        let bytes = try XCTUnwrap(library.transcriptData(id))
        let stalled = LocalPodcastTranscriptions(library: library, transcriber: ScriptedTranscriber(outcome: nil))
        stalled.start(id)
        XCTAssertTrue(stalled.isBusy(id))
        XCTAssertEqual(library.transcript(id), original, "Read along remains available during a retry.")
        stalled.cancel(id)
        try await settle(stalled)
        XCTAssertEqual(library.transcriptData(id), bytes)

        let oversized = transcript(String(repeating: "x", count: PodcastTranscript.maximumBytes))
        let failures: [Result<SpeechTranscription, SpeechTranscriptionError>] = [
            .failure(.noSpeech), .success(.init(lines: oversized.lines, duration: 5))
        ]
        for failure in failures {
            let queue = LocalPodcastTranscriptions(library: library, transcriber: ScriptedTranscriber(outcome: failure))
            queue.start(id)
            try await settle(queue)
            guard case .failed = queue.states[id] else { return XCTFail("An unusable replacement must report failure.") }
            XCTAssertEqual(library.transcriptData(id), bytes)
            XCTAssertEqual(library.transcript(id), original)
        }

        let replacement = transcript("こんばんは。")
        let retry = LocalPodcastTranscriptions(library: library, transcriber: ScriptedTranscriber(outcome:
            .success(.init(lines: replacement.lines, duration: 5))))
        retry.start(id)
        let restored = transcript("こんにちは。")
        try library.applyBackup(XCTUnwrap(library.backupMeta(id)), transcript: PodcastRules.encoder().encode(restored))
        try await settle(retry)
        XCTAssertEqual(library.transcript(id), restored, "An earlier retry cannot overwrite a newer restore.")
        retry.start(id)
        try await settle(retry)
        XCTAssertEqual(library.transcript(id), replacement)
    }

    @MainActor func testVideoTransferCancellationCannotReleaseAnotherTransferOrTranscription() {
        ScreenAwake.reset()
        defer { ScreenAwake.reset() }
        let first = UUID(), next = UUID()
        ScreenAwake.set(.videoTransfer(first), true)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        ScreenAwake.set(.videoTransfer(first), false)
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        ScreenAwake.set(.videoTransfer(next), true)
        ScreenAwake.set(.videoTransfer(first), false)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        ScreenAwake.set(.transcription, true)
        ScreenAwake.set(.videoTransfer(next), false)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        ScreenAwake.set(.transcription, false)
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    }

    @MainActor func testAppleVideoTranscriptionRequiresOptInAndPreservesManualTracks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("Clip.mp4")
        let recording = root.appendingPathComponent("Voice.wav")
        let video = root.appendingPathComponent("Movie.mov")
        try await VideoTestClip.write(to: source, seconds: 3)
        try Self.silentWAV(seconds: 3).write(to: recording)
        let composition = AVMutableComposition()
        let range = CMTimeRange(start: .zero, duration: CMTime(seconds: 3, preferredTimescale: 600))
        for (url, kind) in [(source, AVMediaType.video), (recording, .audio)] {
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: kind)
            let target = try XCTUnwrap(composition.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid))
            try target.insertTimeRange(range, of: XCTUnwrap(tracks.first), at: .zero)
        }
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await exporter.export(to: video, as: .mov)
        let store = VideoLibraryStore(directory: root.appendingPathComponent("Library"))
        await store.importURLs([video, source], openForPlayback: true)
        let movie = try XCTUnwrap(store.movies.first(where: { $0.title == "Movie" }))
        if #available(iOS 26, *) { XCTAssertEqual(store.pendingSubtitleOffers.count, 2) }
        let lines = [PodcastTranscriptLine(start: 0.123, end: 2.7, text: "朝の散歩。", english: nil)]
        let queue = LocalPodcastTranscriptions(transcriber: ScriptedTranscriber(outcome: .success(.init(lines: lines, duration: 3))))
        XCTAssertNil(try store.track(for: movie))
        XCTAssertTrue(queue.isIdle)
        queue.startVideo(movie, store: store)
        queue.startVideo(movie, store: store)
        try await settle(queue)
        XCTAssertTrue(queue.states.isEmpty, "\(queue.states)")
        let reopened = VideoLibraryStore(directory: store.root)
        let track = try XCTUnwrap(reopened.track(for: movie))
        XCTAssertEqual(track.cues.first?.text, "朝の散歩。")
        XCTAssertEqual(track.cues.first?.start, 0.123)
        XCTAssertEqual(track.cues.first?.end, 2.7)
        XCTAssertFalse(store.pendingSubtitleOffers.contains { $0.id == movie.id })
        let manual = root.appendingPathComponent("Manual.srt")
        try "1\n00:00:00,100 --> 00:00:02,500\n手動".write(to: manual, atomically: true, encoding: .utf8)
        try await store.attachSubtitle(manual, to: movie.id)
        queue.startVideo(movie, store: store)
        XCTAssertEqual(queue.completed, 1)
        XCTAssertTrue(queue.isIdle)
        XCTAssertEqual(try store.track(for: movie)?.cues.first?.text, "手動")
        XCTAssertEqual(try store.track(for: movie)?.cues.first?.start, 0.1)
        XCTAssertEqual(try store.track(for: movie)?.cues.first?.end, 2.5)
        let silent = try XCTUnwrap(store.movies.first(where: { $0.title == "Clip" }))
        queue.startVideo(silent, store: store)
        queue.cancelVideo(silent.id)
        try await settle(queue)
        XCTAssertNil(try store.track(for: silent))

        // A manual track must unblock the shared queue while recognition is still running.
        let stalled = LocalPodcastTranscriptions(transcriber: ScriptedTranscriber(outcome: nil))
        let other = VideoLibraryStore(directory: root.appendingPathComponent("ManualTracks"),
                                      cancelTranscription: stalled.cancelVideo)
        await other.importURLs([video, source])
        let active = try XCTUnwrap(other.movies.first(where: { $0.title == "Movie" }))
        let waiting = try XCTUnwrap(other.movies.first(where: { $0.title == "Clip" }))
        let activeKey = VideoSpeechJob.key(active.id)
        stalled.startVideo(active, store: other)
        stalled.startVideo(waiting, store: other)
        defer { stalled.cancelVideo(active.id); stalled.cancelVideo(waiting.id) }
        for _ in 0..<500 where stalled.states[activeKey] != .transcribing(0.5) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(stalled.states[activeKey], .transcribing(0.5))
        XCTAssertEqual(stalled.states[VideoSpeechJob.key(waiting.id)], .waiting)
        do {
            try await other.attachSubtitle(root.appendingPathComponent("Missing.srt"), to: active.id)
            XCTFail("An unreadable file must not replace a running transcription.")
        } catch {}
        XCTAssertTrue(stalled.isBusy(activeKey))
        try await other.attachSubtitle(manual, to: waiting.id)
        XCTAssertNil(stalled.states[VideoSpeechJob.key(waiting.id)])
        XCTAssertTrue(stalled.isBusy(activeKey))
        try await other.attachSubtitle(manual, to: active.id)
        XCTAssertNil(stalled.states[activeKey])
        try await settle(stalled)
        XCTAssertEqual(stalled.completed, 1)
        XCTAssertEqual(try other.track(for: active)?.cues.first?.text, "手動")
    }

    @MainActor func testSpeechAudioExtractionFromSelectedMedia() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("Speech.wav")
        try Self.silentWAV(seconds: 3).write(to: file)
        let source = ProcessInfo.processInfo.environment["HOSHI_MP3_FIXTURE"].map { URL(fileURLWithPath: $0) } ?? file
        let podcasts = LocalPodcastLibrary(root: root.appendingPathComponent("Recordings"))
        let lines = [PodcastTranscriptLine(start: 0.1, end: 2.8, text: "本を読みます。", english: nil)]
        let queue = LocalPodcastTranscriptions(library: podcasts, transcriber: ScriptedTranscriber(outcome: .success(.init(lines: lines, duration: 3))))
        let episode = try await podcasts.importAudio(from: source)
        let imported = try XCTUnwrap(podcasts.audioURL(episode.id))
        XCTAssertEqual(imported.pathExtension, source.pathExtension.lowercased())
        let audio = try AVAudioFile(forReading: imported)
        XCTAssertGreaterThan(audio.length, 0)
        XCTAssertFalse(podcasts.hasTranscript(episode.id))
        XCTAssertTrue(queue.isIdle)
        queue.startConfirmedRecordings([episode.id])
        try await settle(queue)
        XCTAssertEqual(podcasts.transcript(episode.id)?.lines, lines)
        XCTAssertTrue(StorageCleanup.isAppTemporary("seiun-speech-previous-job"))
        XCTAssertFalse(StorageCleanup.isAppTemporary(StorageCleanup.speechSessionPrefix + "active"))
        print("Recording QA: \(imported.pathExtension) decoded, transcription opt-in and timed transcript saved")

        #if targetEnvironment(simulator)
        guard let path = ProcessInfo.processInfo.environment["HOSHI_VIDEO_FIXTURES"] else { return }
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)
        for file in files.filter(VideoOpenedFile.isVideo) {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let extracted = try await VideoSpeechAudio.extract(file, folder: folder, selection: nil)
            let audio = try AVAudioFile(forReading: extracted)
            XCTAssertGreaterThan(audio.length, 0)
            print("Speech audio QA \(file.pathExtension) to \(extracted.pathExtension): \(Double(audio.length) / audio.fileFormat.sampleRate) seconds")
        }
        #endif
    }

    /// AVFoundation does not open an MKV, so VLC reads its audio. These bytes are a WAV that only VLC
    /// recognises by its contents.
    @MainActor func testVideoAudioReadByVLCIsNeitherGivenUpAtItsStartNorCutShort() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = root.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        func folder() throws -> URL {
            let url = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        // Looking at VLC at once meets the stopped state it has before it opens the file.
        let short = media.appendingPathComponent("short.mkv")
        try Self.silentWAV(seconds: 3).write(to: short)
        for _ in 0..<10 {
            let audio = try await VideoSpeechAudio.extract(short, folder: folder(), selection: nil, polling: .zero)
            XCTAssertEqual(audio.pathExtension, "wav", "VLC read it")
            let file = try AVAudioFile(forReading: audio)
            XCTAssertEqual(Double(file.length) / file.fileFormat.sampleRate, 3, accuracy: 0.2)
        }

        let long = media.appendingPathComponent("long.mkv")
        try Self.silentWAV(seconds: 7200).write(to: long)
        let movie = LocalMovie(id: try ContentHash.movie(at: long), title: "Long", bookmark: Data(), localVideoFile: "long.mkv", addedAt: Date())
        let complete = try AVAudioFile(forReading: await VideoSpeechAudio.prepare(movie, root: root, folder: folder(), selection: nil))
        XCTAssertEqual(Double(complete.length) / complete.fileFormat.sampleRate, 7200, accuracy: 1)

        // The rest of the file disappears while it is being read.
        let output = try folder()
        let job = Task { try await VideoSpeechAudio.prepare(movie, root: root, folder: output, selection: nil) }
        let wav = output.appendingPathComponent("Speech.wav")
        func written() -> Int { (try? FileManager.default.attributesOfItem(atPath: wav.path)[.size] as? Int) ?? 0 }
        for _ in 0..<2000 where written() < 100_000 { try await Task.sleep(for: .milliseconds(2)) }
        let handle = try FileHandle(forWritingTo: long)
        try handle.truncate(atOffset: 1_000_000)
        try handle.close()
        do {
            let audio = try await job.value
            let file = try AVAudioFile(forReading: audio)
            XCTFail("\(Double(file.length) / file.fileFormat.sampleRate) of 7200 seconds were taken for the whole movie")
        } catch { XCTAssertEqual(error as? SpeechTranscriptionError, .unreadableAudio) }
    }

    /// iOS 26 can fail at the end of an exact ten-second M4A when the recognizer
    /// reads the file itself. Exercise our decoder without downloading a speech model.
    func testSpeechInputDrainsExactDurationAACIncludingItsFinalPartialBuffer() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Speech input requires iOS 26.") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let output = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 96_000
        ])
        let second = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: 48_000))
        second.frameLength = second.frameCapacity
        for channel in 0..<Int(second.format.channelCount) {
            try XCTUnwrap(second.floatChannelData)[channel].update(repeating: 0, count: Int(second.frameLength))
        }
        for _ in 0..<10 { try output.write(from: second) }
        output.close()
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                 channels: 1, interleaved: false))
        let reader = try SpeechFileInput(url: url, format: format)
        var seconds: [Double] = []
        while let input = try await reader.next() {
            if #available(iOS 27, *) {
                XCTAssertEqual(input.bufferFormat, format)
                seconds.append(input.bufferDuration.seconds)
            } else {
                XCTAssertEqual(input.buffer.format, format)
                seconds.append(Double(input.buffer.frameLength) / format.sampleRate)
            }
            guard seconds.count < 100 else { return XCTFail("Missing end of audio") }
        }
        XCTAssertTrue(seconds.allSatisfy { $0 > 0 && $0 < 1 })
        XCTAssertLessThan(try XCTUnwrap(seconds.last), try XCTUnwrap(seconds.first))
        XCTAssertEqual(seconds.reduce(0, +), 10, accuracy: 0.01)
    }

    func testVideoSpeechRetryReadsOnlySelectedPCMAtDifferentOutputRate() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Speech input requires iOS 26.") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let output = try AVAudioFile(forWriting: url, settings: source.settings)
        let second = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 48_000))
        second.frameLength = second.frameCapacity
        for index in 0..<6 {
            try XCTUnwrap(second.floatChannelData)[0].update(repeating: index == 3 ? 0.4 : 0, count: 48_000)
            try output.write(from: second)
        }
        output.close()
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        let reader = try SpeechFileInput(url: url, format: format, trackActivity: true)
        try await reader.select(2..<4.25, sourceRate: 48_000)
        var seconds = 0.0
        while let input = try await reader.next() {
            if #available(iOS 27, *) { seconds += input.bufferDuration.seconds }
            else { seconds += Double(input.buffer.frameLength) / format.sampleRate }
            XCTAssertLessThan(seconds, 3)
        }
        XCTAssertEqual(seconds, 2.25, accuracy: 0.001)
        let active = await reader.audibleSeconds
        XCTAssertTrue(active.contains(1))
    }

    func testSpeechInputRejectsInvalidAudio() throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Speech input requires iOS 26.") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("invalid".utf8).write(to: url)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        XCTAssertThrowsError(try SpeechFileInput(url: url, format: format)) {
            XCTAssertEqual($0 as? SpeechTranscriptionError, .unreadableAudio)
        }
    }

    /// Runs Apple's speech model, which the release gate's simulator may not have. Set
    /// HOSHI_SPEECH_FIXTURE (TEST_RUNNER_HOSHI_SPEECH_FIXTURE for xcodebuild) to a Japanese
    /// recording to run it.
    func testAppleTranscriberProducesTimedJapaneseLines() async throws {
        let path = ProcessInfo.processInfo.environment["HOSHI_SPEECH_FIXTURE"] ?? ""
        try XCTSkipIf(path.isEmpty, "No speech fixture was supplied.")
        let transcriber = AppleJapaneseTranscriber()
        try XCTSkipUnless(transcriber.isSupported, "Transcription needs iOS 26 or later.")
        let result: SpeechTranscription
        do { result = try await transcriber.transcribe(audio: URL(fileURLWithPath: path)) { _ in } }
        catch SpeechTranscriptionError.languageUnavailable { throw XCTSkip("This simulator or device has no usable Japanese speech model.") }
        let id = String(repeating: "a", count: 64)
        let transcript = try XCTUnwrap(PodcastTranscript(episode: id, duration: result.duration, lines: result.lines).validated(episodeID: id))
        XCTAssertEqual(transcript.lines.count, result.lines.count, "Every recognised line is usable by the player.")
        XCTAssertTrue(result.lines.contains { $0.text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) } }, "Expected Japanese text.")
        XCTAssertGreaterThan(result.duration, 0)
        for line in result.lines { print("SPEECH-LINE \(String(format: "%.2f–%.2f", line.start, line.end)) \(line.text)") }
    }

    @MainActor private func settle(_ backups: LocalPodcastBackups) async throws {
        for _ in 0..<500 where !backups.isIdle { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(backups.isIdle, "The backup did not finish.")
    }

    @MainActor func testDelayedRecordingRestoreKeepsNewerEditsAndCanBeRetried() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("episode.wav")
        try Self.silentWAV(seconds: 5).write(to: source)
        let store = BookSyncRecordingBackup(transport: RecordingMemoryKV())
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("library"))
        let reader: any PodcastMediaLibrary = library
        let backups = LocalPodcastBackups(library: library) { (store, .library, "account") }
        let id = try await library.importAudio(from: source).id
        func transcript(_ text: String) -> PodcastTranscript {
            PodcastTranscript(episode: id, duration: 5, lines: [.init(start: 0, end: 3, text: text, english: nil)])
        }
        let original = transcript("朝")
        try library.saveTranscript(original, id: id)
        await backups.refresh()
        backups.upload(id)
        try await settle(backups)
        XCTAssertEqual(backups.status(id), .backedUp)
        let first = reader.transcriptRevision(id)

        // Both mutations run before the main actor can resume the restore.
        backups.useBackup(id)
        library.rename(id, to: "New title")
        try await settle(backups)
        XCTAssertEqual(backups.errors[id], RecordingBackupError.localChange.errorDescription)
        XCTAssertEqual(library.episodes.first?.title, "New title")
        XCTAssertEqual(reader.transcriptRevision(id), first)

        backups.useBackup(id)
        try library.saveTranscript(transcript("夜"), id: id)
        try await settle(backups)
        XCTAssertEqual(backups.errors[id], RecordingBackupError.localChange.errorDescription)
        XCTAssertEqual(library.transcript(id), transcript("夜"))
        let edited = reader.transcriptRevision(id)
        XCTAssertNotEqual(edited, first)

        backups.useBackup(id)
        try await settle(backups)
        XCTAssertNil(backups.errors[id])
        XCTAssertEqual(library.transcript(id), original)
        XCTAssertNotEqual(reader.transcriptRevision(id), edited)
        XCTAssertEqual(library.episodes.first?.title, "episode")
    }

    @MainActor func testRecordingBackupRoundTripsBetweenDevicesThroughTheLibraryAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("朝の散歩.wav")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Self.silentWAV(seconds: 5).write(to: source)
        let kv = RecordingMemoryKV()
        let store = BookSyncRecordingBackup(transport: kv)
        let phone = LocalPodcastLibrary(root: root.appendingPathComponent("phone"))
        let tablet = LocalPodcastLibrary(root: root.appendingPathComponent("tablet"))
        let phoneBackups = LocalPodcastBackups(library: phone) { (store, .library, "account") }
        let tabletBackups = LocalPodcastBackups(library: tablet) { (store, .library, "account") }
        let added = try await phone.importAudio(from: source)
        try phone.saveTranscript(PodcastTranscript(episode: added.id, duration: 5, lines: [.init(start: 0, end: 2, text: "朝の散歩", english: nil)]), id: added.id)
        let audio = "recordings/\(added.id)/audio.wav", transcript = "recordings/\(added.id)/transcript.json", meta = "recordings/\(added.id)/meta.json"

        await phoneBackups.refresh()
        XCTAssertEqual(phoneBackups.status(added.id), .notBackedUp)
        let untouched = await kv.writes
        XCTAssertEqual(untouched, [], "Nothing leaves the device before the reader asks.")
        phoneBackups.upload(added.id)
        try await settle(phoneBackups)
        XCTAssertNil(phoneBackups.errors[added.id])
        XCTAssertEqual(phoneBackups.status(added.id), .backedUp)
        let firstWrites = await kv.writes
        XCTAssertEqual(firstWrites, [audio, transcript, meta], "The description goes last, so a half-sent recording is never listed.")

        await tabletBackups.refresh()
        XCTAssertEqual(tabletBackups.remoteOnly.map(\.id), [added.id])
        XCTAssertEqual(tabletBackups.remoteOnly.first?.audioBytes, Int64(Self.silentWAV(seconds: 5).count))
        tabletBackups.download(added.id)
        try await settle(tabletBackups)
        XCTAssertNil(tabletBackups.errors[added.id])
        XCTAssertEqual(tablet.episodes.map(\.id), [added.id], "A restored recording keeps its identity.")
        XCTAssertEqual(tablet.episodes.first?.title, "朝の散歩")
        XCTAssertEqual(tablet.transcript(added.id), phone.transcript(added.id))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(tablet.audioURL(added.id))), try Data(contentsOf: XCTUnwrap(phone.audioURL(added.id))))
        XCTAssertEqual(tabletBackups.status(added.id), .backedUp)
        XCTAssertTrue(tabletBackups.remoteOnly.isEmpty)
        XCTAssertEqual(LocalPodcastLibrary(root: tablet.root).episodes.map(\.id), [added.id], "The restore survives a relaunch.")
        tabletBackups.download(added.id)
        XCTAssertTrue(tabletBackups.isIdle, "A recording already on the device is not fetched again.")

        phone.rename(added.id, to: "散歩")
        XCTAssertEqual(phoneBackups.status(added.id), .differs)
        await kv.forgetWrites()
        phoneBackups.upload(added.id)
        try await settle(phoneBackups)
        let secondWrites = await kv.writes
        XCTAssertEqual(secondWrites, [meta], "Unchanged audio and transcript are not sent again.")
        XCTAssertEqual(phoneBackups.status(added.id), .backedUp)

        await tabletBackups.refresh()
        XCTAssertEqual(tabletBackups.status(added.id), .differs)
        XCTAssertTrue(tabletBackups.backupHasOtherCopy(added.id))
        XCTAssertEqual(tablet.episodes.first?.title, "朝の散歩", "A differing backup never overwrites the device on its own.")
        tabletBackups.useBackup(added.id)
        try await settle(tabletBackups)
        XCTAssertEqual(tablet.episodes.first?.title, "散歩")
        XCTAssertEqual(tabletBackups.status(added.id), .backedUp)

        tablet.removeTranscript(added.id)
        XCTAssertEqual(tabletBackups.status(added.id), .differs)
        tabletBackups.useBackup(added.id)
        try await settle(tabletBackups)
        XCTAssertEqual(tablet.transcript(added.id), phone.transcript(added.id), "A transcript made on one device reaches the other.")

        XCTAssertTrue(phoneBackups.canDeleteLocal(added.id))
        phoneBackups.removeBackup(added.id)
        XCTAssertFalse(phoneBackups.canDeleteLocal(added.id), "Do not let one device delete both copies in parallel.")
        try await settle(phoneBackups)
        XCTAssertTrue(phoneBackups.canDeleteLocal(added.id))
        XCTAssertEqual(tabletBackups.status(added.id), .backedUp, "A cached list alone cannot guarantee a second copy.")
        await tabletBackups.refresh()
        XCTAssertEqual(tabletBackups.status(added.id), .notBackedUp)
        let remaining = await kv.bodies.count
        XCTAssertEqual(remaining, 0)
        let removals = await kv.writes.filter { $0.hasPrefix("delete ") }
        XCTAssertEqual(removals.first, "delete " + meta, "The description goes first, so a half-removed recording is never listed.")
        XCTAssertEqual(phoneBackups.status(added.id), .notBackedUp)
        XCTAssertEqual(phone.episodes.map(\.id), [added.id], "Removing a backup keeps the copy on the device.")
        XCTAssertNotNil(phone.transcript(added.id))
    }

    @MainActor func testRemovingBackupRequiresTheVersionReviewedByTheUser() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LocalPodcastLibrary(root: root)
        let kv = RecordingMemoryKV()
        let store = BookSyncRecordingBackup(transport: kv)
        let backups = LocalPodcastBackups(library: library) { (store, .library, "account") }
        let id = String(repeating: "b", count: 64)
        var meta = RecordingBackupMeta(id: id, title: "Initial", addedAt: Date(),
                                       durationSeconds: 5, fileExtension: "wav")
        let description = BookSyncRecordingBackup.metaKey(id)
        let audio = BookSyncRecordingBackup.audioKey(id, "wav")
        let text = BookSyncRecordingBackup.transcriptKey(id)
        await kv.seed(description, try RecordingBackupCoding.encode(meta))
        await kv.seed(audio, Self.silentWAV(seconds: 5))
        await backups.refresh()
        XCTAssertEqual(backups.remoteOnly.map(\.id), [id])

        func expectConflict() async throws {
            let before = await kv.bodies
            backups.removeBackup(id)
            try await settle(backups)
            let after = await kv.bodies
            XCTAssertEqual(backups.errors[id], RecordingBackupError.changed.errorDescription)
            XCTAssertEqual(before, after, "Unseen remote changes must survive a stale deletion.")
            XCTAssertNotNil(backups.remote[id])
            await backups.refresh()
            XCTAssertNil(backups.errors[id])
        }

        await kv.seed(text, Data("new transcript".utf8))
        try await expectConflict()
        meta.title = "Revised"
        await kv.seed(description, try RecordingBackupCoding.encode(meta))
        try await expectConflict()
        await kv.seed(text, Data("replaced transcript".utf8))
        try await expectConflict()
        let writes = await kv.writes
        XCTAssertTrue(writes.isEmpty)
        backups.removeBackup(id)
        try await settle(backups)
        XCTAssertNil(backups.errors[id])
        let remaining = await kv.bodies
        XCTAssertTrue(remaining.isEmpty)
    }

    func testInterruptedRecordingRemovalIsRetryableAndPreservesNewRemoteFiles() async throws {
        let id = String(repeating: "c", count: 64)
        let meta = RecordingBackupMeta(id: id, title: "初回", addedAt: .now, durationSeconds: 5, fileExtension: "wav")
        let description = BookSyncRecordingBackup.metaKey(id), audio = BookSyncRecordingBackup.audioKey(id, "wav")
        let text = BookSyncRecordingBackup.transcriptKey(id)
        let kv = RecordingMemoryKV()
        let store = BookSyncRecordingBackup(transport: kv)
        await kv.seed(description, try RecordingBackupCoding.encode(meta))
        await kv.seed(audio, Self.silentWAV(seconds: 5))
        await kv.seed(text, Data("first".utf8))
        let listing = try await store.list()
        let reviewed = try XCTUnwrap(listing.first)
        let newer = Data("second".utf8)
        await kv.replaceBeforeDelete(text, with: newer)
        do {
            try await store.delete(reviewed)
            XCTFail("The transcript changed during the removal.")
        } catch let error as RecordingBackupError { XCTAssertEqual(error, .changed) }
        let current = try await store.list()
        let revised = try XCTUnwrap(current.first)
        XCTAssertEqual(revised.transcriptHash, RecordingBackupCoding.hash(newer))
        let before = await kv.bodies
        await kv.fail(HttpSyncError("Connection lost"), onlyKeysEnding: "audio.wav")
        do {
            try await store.delete(revised)
            XCTFail("The last delete was interrupted.")
        } catch is HttpSyncError {}
        await kv.fail(nil)
        let after = await kv.bodies
        XCTAssertEqual(after, before)
        try await store.delete(revised)
        try await store.delete(revised)
        let remaining = await kv.bodies
        XCTAssertTrue(remaining.isEmpty)
    }

    @MainActor func testGuardedDeletePreservesReplacedAudioWithoutRestoringStaleMetadata() async throws {
        let id = String(repeating: "c", count: 64)
        let meta = RecordingBackupMeta(id: id, title: "初回", addedAt: .now, durationSeconds: 5, fileExtension: "wav")
        let description = BookSyncRecordingBackup.metaKey(id), audio = BookSyncRecordingBackup.audioKey(id, "wav")
        let text = BookSyncRecordingBackup.transcriptKey(id)
        let kv = RecordingMemoryKV()
        let store = BookSyncRecordingBackup(transport: HttpSyncCurrentTransport(base: kv, stillCurrent: { true }))
        await kv.seed(description, try RecordingBackupCoding.encode(meta))
        await kv.seed(audio, Self.silentWAV(seconds: 5))
        await kv.seed(text, Data("first".utf8))
        let listing = try await store.list()
        let reviewed = try XCTUnwrap(listing.first)
        let replacement = Self.silentWAV(seconds: 6)
        await kv.replaceBeforeDelete(audio, with: replacement)
        do {
            try await store.delete(reviewed)
            XCTFail("The reviewed audio was replaced during removal.")
        } catch let error as RecordingBackupError { XCTAssertEqual(error, .changed) }
        let remaining = await kv.bodies
        XCTAssertEqual(remaining[audio], replacement)
        XCTAssertNil(remaining[description])
        XCTAssertNil(remaining[text])
    }

    func testCloudBackupRemovalRejectsStaleMetadataWithoutFetchingAssets() throws {
        let id = String(repeating: "d", count: 64)
        let record = CKRecord(recordType: ICloudRecordingBackup.type,
                              recordID: CKRecord.ID(recordName: id, zoneID: ICloudRecordingBackup.zoneID))
        record["title"] = "Morning"
        record["addedAt"] = Date()
        record["durationSeconds"] = 5.0
        record["fileExtension"] = "wav"
        record["audioBytes"] = Int64(1200)
        let reviewed = try XCTUnwrap(ICloudRecordingBackup.entry(record))
        try reviewed.checkReviewedCopy(ICloudRecordingBackup.entry(record))
        record["title"] = "Evening"
        XCTAssertThrowsError(try reviewed.checkReviewedCopy(ICloudRecordingBackup.entry(record)))
        record["title"] = "Morning"
        record["transcriptHash"] = "new"
        XCTAssertThrowsError(try reviewed.checkReviewedCopy(ICloudRecordingBackup.entry(record)))
        var tagged = reviewed
        tagged.revision = "prior"
        XCTAssertThrowsError(try tagged.checkReviewedCopy(reviewed))
    }

    @MainActor func testRecordingUpdateRestoresFilesRemovedByAnotherDevice() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("episode.wav")
        let audio = Self.silentWAV(seconds: 5)
        try audio.write(to: source)
        let kv = RecordingMemoryKV()
        let store = BookSyncRecordingBackup(transport: kv)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("phone"))
        let backups = LocalPodcastBackups(library: library) { (store, .library, "account") }
        let id = try await library.importAudio(from: source).id
        try library.saveTranscript(PodcastTranscript(episode: id, duration: 5,
            lines: [.init(start: 0, end: 2, text: "朝の散歩", english: nil)]), id: id)
        backups.upload(id)
        try await settle(backups)
        XCTAssertEqual(backups.status(id), .backedUp)

        // Another device removes the copy before this device refreshes its list.
        try await store.delete(XCTUnwrap(backups.remote[id]))
        library.rename(id, to: "改題")
        XCTAssertEqual(backups.status(id), .differs)
        backups.upload(id)
        try await settle(backups)
        XCTAssertNil(backups.errors[id])
        let listing = try await store.list()
        let entry = try XCTUnwrap(listing.first)
        XCTAssertEqual(entry.meta.title, "改題")
        let restored = root.appendingPathComponent("restored.wav")
        let transcript = try await store.download(entry, audioTo: restored) { _ in }
        XCTAssertEqual(transcript, library.transcriptData(id))
        XCTAssertEqual(try Data(contentsOf: restored), audio)
    }

    @MainActor func testRecordingUpdateProtectsTranscriptOnReadFailureOrUnseenChange() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("episode.wav")
        try Self.silentWAV(seconds: 5).write(to: source)
        let kv = RecordingMemoryKV()
        let store = BookSyncRecordingBackup(transport: kv)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("phone"))
        let backups = LocalPodcastBackups(library: library) { (store, .library, "account") }
        let id = try await library.importAudio(from: source).id
        let original = PodcastTranscript(episode: id, duration: 5, lines: [.init(start: 0, end: 2, text: "朝", english: nil)])
        try library.saveTranscript(original, id: id)
        backups.upload(id)
        try await settle(backups)
        XCTAssertNil(backups.errors[id])
        await kv.forgetWrites()

        let transcript = library.root.appendingPathComponent(id).appendingPathComponent("transcript.json")
        try Data("{}".utf8).write(to: transcript)
        backups.upload(id)
        try await settle(backups)
        XCTAssertEqual(backups.errors[id], RecordingBackupError.unreadableTranscript.errorDescription)
        try fm.removeItem(at: transcript)
        try fm.createDirectory(at: transcript, withIntermediateDirectories: false)
        backups.upload(id)
        try await settle(backups)
        XCTAssertEqual(backups.errors[id], RecordingBackupError.unreadableTranscript.errorDescription)

        try fm.removeItem(at: transcript)
        var newer = original
        newer.lines[0].text = "朝の散歩"
        let key = BookSyncRecordingBackup.transcriptKey(id)
        await kv.seed(key, try PodcastRules.encoder().encode(newer))
        try library.saveTranscript(original, id: id)
        backups.upload(id)
        try await settle(backups)
        XCTAssertEqual(backups.errors[id], RecordingBackupError.changed.errorDescription)
        library.removeTranscript(id)
        backups.upload(id)
        try await settle(backups)
        XCTAssertEqual(backups.errors[id], RecordingBackupError.changed.errorDescription)
        let writes = await kv.writes
        XCTAssertTrue(writes.isEmpty)
        await kv.fail(HttpSyncError("offline"))
        await backups.refresh()
        XCTAssertEqual(backups.errors[id], RecordingBackupError.changed.errorDescription)
        await kv.fail(nil)
        await backups.refresh()
        XCTAssertNil(backups.errors[id], "A successful refresh resolves the stale warning before the next transfer.")
        XCTAssertEqual(backups.status(id), .differs)
        backups.upload(id)
        try await settle(backups)
        XCTAssertNil(backups.errors[id], "After a refresh the reader can explicitly replace the current copy.")
        let remaining = await kv.bodies[key]
        XCTAssertNil(remaining)
    }

    func testRecordingCanRepairHiddenBackupAfterItsAudioWasRemoved() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: source) }
        try Self.silentWAV(seconds: 5).write(to: source)
        let id = String(repeating: "b", count: 64)
        var meta = RecordingBackupMeta(id: id, title: "散歩", addedAt: .now, durationSeconds: 5, fileExtension: "wav")
        let kv = RecordingMemoryKV()
        let store = BookSyncRecordingBackup(transport: kv)
        await kv.seed(BookSyncRecordingBackup.metaKey(id), try RecordingBackupCoding.encode(meta))
        let listing = try await store.list()
        XCTAssertTrue(listing.isEmpty)
        meta.title = "朝の散歩"
        try await store.upload(.init(meta: meta, audio: source, transcript: nil), replacing: nil) { _ in }
        let repaired = try await store.list()
        XCTAssertEqual(repaired.first?.meta.title, meta.title)
    }

    func testRecordingStaleRenameCannotOverwriteAnotherDevicesEdits() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: source) }
        let audio = Self.silentWAV(seconds: 5)
        try audio.write(to: source)
        let id = String(repeating: "c", count: 64)
        let original = RecordingBackupMeta(id: id, title: "散歩", addedAt: .now, durationSeconds: 5, fileExtension: "wav")
        var renamed = original
        renamed.title = "朝の散歩"
        let kv = RecordingMemoryKV()
        let store = BookSyncRecordingBackup(transport: kv)
        let key = BookSyncRecordingBackup.metaKey(id)
        await kv.seed(key, try RecordingBackupCoding.encode(original))
        await kv.seed(BookSyncRecordingBackup.audioKey(id, "wav"), audio)
        let listed = try await store.list().first
        let update = RecordingBackupUpload(meta: original, audio: source, transcript: Data("new transcript".utf8))
        await kv.seed(key, try RecordingBackupCoding.encode(renamed))
        let snapshot = await kv.bodies
        do {
            try await store.upload(update, replacing: listed) { _ in }
            XCTFail("A rename on another device must be reviewed before updating this recording.")
        } catch let error as RecordingBackupError { XCTAssertEqual(error, .changed) }
        let contents = await kv.bodies
        XCTAssertTrue(contents == snapshot, "No metadata, transcript or audio should change before the conflict is resolved.")
        let refreshed = try await store.list().first
        XCTAssertEqual(refreshed?.meta.title, renamed.title)
        try await store.upload(update, replacing: refreshed) { _ in }
        let afterRetry = try await store.list().first
        XCTAssertEqual(afterRetry?.meta.title, original.title)
        XCTAssertNotNil(afterRetry?.transcriptHash)
    }

    func testRemovingTranscriptDoesNotDeleteAnUnseenReplacement() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: source) }
        let audio = Self.silentWAV(seconds: 5)
        try audio.write(to: source)
        let id = String(repeating: "c", count: 64)
        let meta = RecordingBackupMeta(id: id, title: "散歩", addedAt: .now, durationSeconds: 5, fileExtension: "wav")
        let key = BookSyncRecordingBackup.transcriptKey(id)
        let kv = RecordingMemoryKV()
        let store = BookSyncRecordingBackup(transport: kv)
        await kv.seed(BookSyncRecordingBackup.metaKey(id), try RecordingBackupCoding.encode(meta))
        await kv.seed(BookSyncRecordingBackup.audioKey(id, "wav"), audio)
        await kv.seed(key, Data("listed".utf8))
        let listed = try await store.list().first
        let newer = Data("published by the other device".utf8)
        await kv.replaceAfterListing(key, with: newer)
        let update = RecordingBackupUpload(meta: meta, audio: source, transcript: nil)
        do {
            try await store.upload(update, replacing: listed) { _ in }
            XCTFail("The other device replaced the listed transcript before removal.")
        } catch let error as RecordingBackupError { XCTAssertEqual(error, .changed) }
        let afterConflict = await kv.bodies[key]
        XCTAssertEqual(afterConflict, newer)
        let refreshed = try await store.list().first
        XCTAssertEqual(refreshed?.transcriptHash, RecordingBackupCoding.hash(newer))
        try await store.upload(update, replacing: refreshed) { _ in }
        let removed = await kv.bodies[key]
        XCTAssertNil(removed, "Explicit replacement of the reviewed version still works.")
    }

    func testRecordingUpdatePreservesConcurrentTranscriptAndTitleWrites() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: source) }
        try Self.silentWAV(seconds: 5).write(to: source)
        let id = String(repeating: "a", count: 64)
        let meta = RecordingBackupMeta(id: id, title: "散歩", addedAt: .now, durationSeconds: 5, fileExtension: "wav")
        let transcriptKey = BookSyncRecordingBackup.transcriptKey(id)
        let metaKey = BookSyncRecordingBackup.metaKey(id)
        let local = Data("local".utf8)
        let upload = RecordingBackupUpload(meta: meta, audio: source, transcript: local)
        var renamed = meta
        renamed.title = "別の名前"
        // A concurrent writer can create a previously absent key or update an existing one.
        let races: [(String, Data?, Data)] = [
            (transcriptKey, nil, Data("new".utf8)),
            (transcriptKey, Data("prior".utf8), Data("replacement".utf8)),
            (metaKey, local, try RecordingBackupCoding.encode(renamed))
        ]
        for (key, prior, other) in races {
            let kv = RecordingMemoryKV()
            let store = BookSyncRecordingBackup(transport: kv)
            await kv.seed(metaKey, try RecordingBackupCoding.encode(meta))
            await kv.seed(BookSyncRecordingBackup.audioKey(id, "wav"), Self.silentWAV(seconds: 5))
            if let prior { await kv.seed(transcriptKey, prior) }
            let listed = try await store.list().first
            await kv.replaceAfterListing(key, with: other)
            do {
                try await store.upload(upload, replacing: listed) { _ in }
                XCTFail("The concurrent edit must win until the reader refreshes.")
            } catch let error as RecordingBackupError { XCTAssertEqual(error, .changed) }
            let preserved = await kv.bodies[key]
            XCTAssertEqual(preserved, other)
        }
    }

    func testRecordingRestoreRejectsAReplacedOrDeletedTranscriptUntilRefresh() async throws {
        let kv = RecordingMemoryKV()
        let store = BookSyncRecordingBackup(transport: kv)
        let id = String(repeating: "a", count: 64)
        let meta = RecordingBackupMeta(id: id, title: "散歩", addedAt: .now, durationSeconds: 5, fileExtension: "wav")
        let key = BookSyncRecordingBackup.transcriptKey(id)
        await kv.seed(BookSyncRecordingBackup.metaKey(id), try RecordingBackupCoding.encode(meta))
        await kv.seed(BookSyncRecordingBackup.audioKey(id, "wav"), Self.silentWAV(seconds: 5))
        await kv.seed(key, Data("first".utf8))
        let listing = try await store.list()
        let original = try XCTUnwrap(listing.first)
        await kv.seed(key, Data("second".utf8))
        do {
            _ = try await store.transcript(original)
            XCTFail("The reader selected an earlier copy.")
        } catch let error as RecordingBackupError { XCTAssertEqual(error, .changed) }
        let refreshed = try await store.list()
        let replacement = try XCTUnwrap(refreshed.first)
        let data = try await store.transcript(replacement)
        XCTAssertEqual(data, Data("second".utf8))
        try await kv.delete(key: key)
        do {
            _ = try await store.transcript(replacement)
            XCTFail("A missing transcript cannot silently turn into a successful restore.")
        } catch let error as RecordingBackupError { XCTAssertEqual(error, .changed) }
    }

    @MainActor func testRecordingBackupListsOnlyCompleteRecordingsAndReportsFailures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("episode.wav")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Self.silentWAV(seconds: 5).write(to: source)
        func id(_ digit: Character) -> String { String(repeating: digit, count: 64) }
        func meta(_ id: String, fileExtension: String = "mp3") throws -> Data {
            try RecordingBackupCoding.encode(RecordingBackupMeta(id: id, title: "録音", addedAt: Date(timeIntervalSince1970: 1_800_000_000), durationSeconds: 60, fileExtension: fileExtension))
        }
        let kv = RecordingMemoryKV()
        await kv.seed("recordings/\(id("a"))/meta.json", try meta(id("a")))                       // audio never arrived
        await kv.seed("recordings/\(id("b"))/meta.json", try meta(id("c")))                       // describes another recording
        await kv.seed("recordings/\(id("b"))/audio.mp3", Data([1]))
        await kv.seed("recordings/\(id("d"))/meta.json", Data("{".utf8))                          // not a description
        await kv.seed("recordings/\(id("d"))/audio.mp3", Data([1]))
        await kv.seed("recordings/\(id("e"))/meta.json", try meta(id("e"), fileExtension: "exe")) // not audio
        await kv.seed("recordings/\(id("e"))/audio.exe", Data([1]))
        await kv.seed("recordings/not-a-recording/meta.json", try meta(id("1")))
        await kv.seed("recordings/\(id("2"))/meta.json", Data(count: BookSyncRecordingBackup.maximumMetaBytes + 1))
        await kv.seed("recordings/\(id("2"))/audio.mp3", Data([1]))
        await kv.seed("books/\(id("3"))/meta.json", try meta(id("3")))                            // another lane's key
        await kv.seed("recordings/\(id("f"))/meta.json", try meta(id("f")))
        await kv.seed("recordings/\(id("f"))/audio.mp3", Data([1, 2, 3]))
        let listed = try await BookSyncRecordingBackup(transport: kv).list()
        XCTAssertEqual(listed.map(\.id), [id("f")])
        XCTAssertEqual(listed.first?.audioBytes, 3)
        XCTAssertNil(listed.first?.transcriptHash)

        let other = RecordingMemoryKV()
        let account = Box("first")
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("library"))
        let backups = LocalPodcastBackups(library: library) {
            (BookSyncRecordingBackup(transport: account.value == "first" ? kv : other), .library, account.value)
        }
        await backups.refresh()
        XCTAssertEqual(backups.remoteOnly.map(\.id), [id("f")])
        account.value = "second"
        XCTAssertNotEqual(backups.scopeKey, "first")
        await backups.refresh()
        XCTAssertTrue(backups.remoteOnly.isEmpty, "Another account's recordings are not offered after switching.")

        let added = try await library.importAudio(from: source)
        await other.fail(HttpSyncError("https://library.invalid/secret refused", statusCode: 401))
        backups.upload(added.id)
        try await settle(backups)
        XCTAssertEqual(backups.errors[added.id], "Your library did not accept this device’s token.", "Server text is never shown.")
        XCTAssertEqual(backups.status(added.id), .notBackedUp)
        await backups.refresh()
        XCTAssertEqual(backups.listError, "Your library did not accept this device’s token.")

        await other.fail(HttpSyncError("gone"), onlyKeysEnding: "/meta.json")
        backups.upload(added.id)
        try await settle(backups)
        XCTAssertEqual(backups.errors[added.id], "Could not reach your library. Try again.")
        await other.fail(nil)
        let half = try await BookSyncRecordingBackup(transport: other).list()
        XCTAssertEqual(half, [], "A recording whose upload stopped part-way is not offered to other devices.")
        backups.upload(added.id)
        try await settle(backups)
        XCTAssertNil(backups.errors[added.id])
        XCTAssertEqual(backups.status(added.id), .backedUp)
        await backups.refresh()
        XCTAssertNil(backups.listError)

        library.delete(added.id)
        XCTAssertEqual(backups.remoteOnly.map(\.id), [added.id], "Deleting from the device leaves the backup to download again.")
    }

    @MainActor func testCancellingAndImmediatelyRestartingTranscriptionRunsTheNewAttempt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("retry.wav")
        try Self.silentWAV(seconds: 3).write(to: source)

        let library = LocalPodcastLibrary(root: root.appendingPathComponent("library"))
        let episode = try await library.importAudio(from: source)
        let transcriber = CancelRetryTestTranscriber()
        let queue = LocalPodcastTranscriptions(library: library, transcriber: transcriber)

        queue.start(episode.id)
        for _ in 0..<200 {
            if await transcriber.firstStarted { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let startedFirst = await transcriber.firstStarted
        XCTAssertTrue(startedFirst)

        // Cancel and immediately re-queue while the first task is still unwinding.
        queue.cancel(episode.id)
        queue.start(episode.id)
        XCTAssertEqual(queue.states[episode.id], .waiting)
        // A late progress callback from the cancelled first run must not overwrite .waiting.
        await transcriber.emitLateProgressFromFirst(0.42)
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(queue.states[episode.id], .waiting, "Late progress from a cancelled run must not clobber a re-queued .waiting state.")
        await transcriber.releaseFirst()

        for _ in 0..<400 where !queue.isIdle { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(queue.isIdle)
        let totalAttempts = await transcriber.attempts
        XCTAssertEqual(totalAttempts, 2, "The re-queued transcription must not be dropped when the cancelled attempt unwinds.")
        XCTAssertTrue(library.hasTranscript(episode.id))
        XCTAssertNil(queue.states[episode.id])
    }

    @MainActor func testCorruptLocalPodcastIndexIsBackedUpAndRecordingsAreRescued() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("episode.wav")
        try Self.silentWAV(seconds: 5).write(to: source)

        let libRoot = root.appendingPathComponent("library")
        let library = LocalPodcastLibrary(root: libRoot)
        let added = try await library.importAudio(from: source)
        try library.saveTranscript(PodcastTranscript(episode: added.id, duration: 5, lines: [.init(start: 0, end: 2, text: "テスト", english: nil)]), id: added.id)

        // Corrupt library.json on disk.
        try Data("{corrupt".utf8).write(to: libRoot.appendingPathComponent("library.json"))

        let recovered = LocalPodcastLibrary(root: libRoot)
        XCTAssertEqual(recovered.episodes.map(\.id), [added.id], "Audio on disk must be rescued with its original ID.")
        XCTAssertEqual(recovered.episodes.first?.fileExtension, "wav")
        XCTAssertEqual(recovered.episodes.first?.durationSeconds, 5)
        XCTAssertTrue(recovered.hasTranscript(added.id))
        let backups = try FileManager.default.contentsOfDirectory(atPath: libRoot.path).filter { $0.hasPrefix("library.unreadable-") }
        XCTAssertEqual(backups.count, 1, "The unreadable index must be preserved beside the repaired one.")

        // Corrupt library.json with zero recordings on disk must be moved aside once and not multiply across launches.
        let emptyRoot = root.appendingPathComponent("empty-corrupt")
        try FileManager.default.createDirectory(at: emptyRoot, withIntermediateDirectories: true)
        try Data("{bad".utf8).write(to: emptyRoot.appendingPathComponent("library.json"))
        let firstEmpty = LocalPodcastLibrary(root: emptyRoot)
        XCTAssertTrue(firstEmpty.episodes.isEmpty)
        XCTAssertFalse(firstEmpty.writesBlocked)
        _ = LocalPodcastLibrary(root: emptyRoot)
        let emptyBackups = try FileManager.default.contentsOfDirectory(atPath: emptyRoot.path).filter { $0.hasPrefix("library.unreadable-") }
        XCTAssertEqual(emptyBackups.count, 1, "Moving a corrupt index aside prevents infinite backup copies on empty launches.")

        // An unreadable library.json (e.g., directory/permission failure) blocks writes instead of overwriting.
        let blockedRoot = root.appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: blockedRoot.appendingPathComponent("library.json"), withIntermediateDirectories: true)
        let blocked = LocalPodcastLibrary(root: blockedRoot)
        XCTAssertTrue(blocked.writesBlocked, "Unreadable library.json must block writes rather than treating the library as empty.")
        do {
            _ = try await blocked.importAudio(from: source)
            XCTFail("Expected importAudio to refuse writing when writesBlocked is true.")
        } catch let error as LocalPodcastError {
            XCTAssertEqual(error, .storage)
        }
    }

    @MainActor func testRestoreNeverDeletesAnUnindexedRecordingOrWritesThroughABlockedIndex() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let id = String(repeating: "b", count: 64)
        var meta = RecordingBackupMeta(id: id, title: "散歩", addedAt: .now, durationSeconds: 5, fileExtension: "wav")
        let staged = root.appendingPathComponent("restore.wav")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try Self.silentWAV(seconds: 5).write(to: staged)

        for blocked in [true, false] {
            let folder = root.appendingPathComponent(blocked ? "blocked" : "orphaned")
            if blocked {
                try fm.createDirectory(at: folder.appendingPathComponent("library.json"), withIntermediateDirectories: true)
            }
            let library = LocalPodcastLibrary(root: folder)
            XCTAssertEqual(library.writesBlocked, blocked)
            let existing = folder.appendingPathComponent(id).appendingPathComponent("audio.wav")
            try fm.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.silentWAV(seconds: 2).write(to: existing)
            XCTAssertThrowsError(try library.restore(meta, audio: staged, transcript: nil))
            XCTAssertEqual(try Data(contentsOf: existing), Self.silentWAV(seconds: 2))
            XCTAssertTrue(fm.fileExists(atPath: staged.path))
            XCTAssertTrue(library.episodes.isEmpty)
        }
        meta.durationSeconds = 1e30
        XCTAssertFalse(meta.isUsable, "Reject durations too large for the playback timeline.")
    }

    @MainActor func testOldRecordingListingCannotHideANewBackup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("episode.wav")
        try Self.silentWAV(seconds: 5).write(to: source)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("library"))
        let id = try await library.importAudio(from: source).id
        let kv = RecordingMemoryKV()
        let store = BookSyncRecordingBackup(transport: kv)
        let backups = LocalPodcastBackups(library: library) { (store, .library, "one") }
        await kv.pauseNextListing()
        let stale = Task { await backups.refresh() }
        while !(await kv.listingPaused) { await Task.yield() }
        backups.upload(id)
        try await settle(backups)
        XCTAssertEqual(backups.status(id), .backedUp)
        await kv.resumeListing()
        await stale.value
        XCTAssertEqual(backups.status(id), .backedUp)
    }

    @MainActor func testBackupRejectsTruncatedAudioAndAccountChangesDuringDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = String(repeating: "a", count: 64)
        let meta = RecordingBackupMeta(id: id, title: "散歩", addedAt: .now, durationSeconds: 5, fileExtension: "wav")
        let kv = RecordingMemoryKV()
        let full = Self.silentWAV(seconds: 5)
        await kv.seed("recordings/\(id)/meta.json", try RecordingBackupCoding.encode(meta))
        await kv.seed("recordings/\(id)/audio.wav", full)
        let library = LocalPodcastLibrary(root: root)
        let scope = Box("first")
        let store = BookSyncRecordingBackup(transport: kv)
        let backups = LocalPodcastBackups(library: library) { (store, .library, scope.value) }
        await backups.refresh()
        await kv.seed("recordings/\(id)/audio.wav", Data(full.prefix(100)))
        backups.download(id)
        try await settle(backups)
        XCTAssertEqual(backups.errors[id], RecordingBackupError.invalid.errorDescription)
        XCTAssertTrue(library.episodes.isEmpty)

        await kv.seed("recordings/\(id)/audio.wav", full)
        await kv.onDownload { scope.value = "second" }
        backups.download(id)
        try await settle(backups)
        XCTAssertEqual(scope.value, "second")
        XCTAssertTrue(library.episodes.isEmpty, "A response from the previous account cannot install a recording.")
    }

    @MainActor func testICloudAccountChangeClearsRecordingListAndCancelsPreviousDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = String(repeating: "c", count: 64)
        let meta = RecordingBackupMeta(id: id, title: "散歩", addedAt: .now, durationSeconds: 5, fileExtension: "wav")
        let kv = RecordingMemoryKV()
        await kv.seed("recordings/\(id)/meta.json", try RecordingBackupCoding.encode(meta))
        await kv.seed("recordings/\(id)/audio.wav", Self.silentWAV(seconds: 5))
        let library = LocalPodcastLibrary(root: root)
        let notifications = NotificationCenter()
        let store = BookSyncRecordingBackup(transport: kv)
        let backups = LocalPodcastBackups(library: library, notifications: notifications) { (store, .iCloud, "icloud") }
        await backups.refresh()
        let oldScope = backups.scopeKey
        XCTAssertEqual(backups.remoteOnly.first?.meta.title, meta.title)

        await kv.onDownload { notifications.post(name: .CKAccountChanged, object: nil) }
        backups.download(id)
        try await settle(backups)
        XCTAssertNotEqual(backups.scopeKey, oldScope)
        XCTAssertTrue(backups.remote.isEmpty)
        XCTAssertTrue(backups.activity.isEmpty)
        XCTAssertTrue(library.episodes.isEmpty)

        await kv.fail(HttpSyncError("Offline"))
        await backups.refresh()
        XCTAssertNotNil(backups.listError)
        XCTAssertTrue(backups.remoteOnly.isEmpty, "A failed refresh must not reveal the previous account’s titles.")
    }

    func testICloudRestoreRequiresTheSelectedTranscriptAsset() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let bytes = Data("selected".utf8)
        let hash = RecordingBackupCoding.hash(bytes)
        try bytes.write(to: file)
        let asset = CKAsset(fileURL: file)
        XCTAssertNil(try ICloudRecordingBackup.checkedTranscript(nil, expected: nil))
        XCTAssertEqual(try ICloudRecordingBackup.checkedTranscript(asset, expected: hash), bytes)
        XCTAssertThrowsError(try ICloudRecordingBackup.checkedTranscript(nil, expected: hash)) {
            XCTAssertEqual($0 as? RecordingBackupError, .changed)
        }
        XCTAssertThrowsError(try ICloudRecordingBackup.checkedTranscript(asset, expected: nil)) {
            XCTAssertEqual($0 as? RecordingBackupError, .changed)
        }
        XCTAssertThrowsError(try ICloudRecordingBackup.checkedTranscript(asset, expected: "old")) {
            XCTAssertEqual($0 as? RecordingBackupError, .changed)
        }
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try ICloudRecordingBackup.checkedTranscript(asset, expected: hash)) {
            XCTAssertEqual($0 as? RecordingBackupError, .unreadableTranscript)
        }
    }

    func testICloudRecordingBackupTranslatesPartialFailures() {
        func partial(_ inner: CKError.Code) -> CKError {
            let recordID = CKRecord.ID(recordName: "rec")
            let itemError = CKError(inner)
            return CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [recordID: itemError]])
        }
        XCTAssertEqual(ICloudRecordingBackup.translated(partial(.limitExceeded)) as? RecordingBackupError, .tooLarge)
        XCTAssertEqual(ICloudRecordingBackup.translated(partial(.quotaExceeded)) as? RecordingBackupError, .storageFull)
        XCTAssertEqual(ICloudRecordingBackup.translated(partial(.notAuthenticated)) as? RecordingBackupError, .signedOut)
        XCTAssertEqual(ICloudRecordingBackup.translated(partial(.unknownItem)) as? RecordingBackupError, .missing)
        XCTAssertEqual(ICloudRecordingBackup.translated(partial(.serverRecordChanged)) as? RecordingBackupError, .changed)
        XCTAssertTrue(ICloudRecordingBackup.translated(partial(.operationCancelled)) is CancellationError)
    }

    @MainActor func testRecordingBackupListCachesMetaByEtagAndScopeSwitchClearsActivity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("cache.wav")
        try Self.silentWAV(seconds: 2).write(to: source)

        let id = String(repeating: "a", count: 64)
        let kv = RecordingMemoryKV()
        let metaV1 = try RecordingBackupCoding.encode(RecordingBackupMeta(id: id, title: "第一回", addedAt: Date(timeIntervalSince1970: 1_800_000_000), durationSeconds: 2, fileExtension: "wav"))
        let metaV2 = try RecordingBackupCoding.encode(RecordingBackupMeta(id: id, title: "第一回（改）", addedAt: Date(timeIntervalSince1970: 1_800_000_000), durationSeconds: 2, fileExtension: "wav"))
        await kv.seed("recordings/\(id)/meta.json", metaV1)
        await kv.seed("recordings/\(id)/audio.wav", Data([1, 2, 3]))

        let store = BookSyncRecordingBackup(transport: kv)
        let first = try await store.list()
        XCTAssertEqual(first.first?.meta.title, "第一回")
        let firstReads = await kv.reads
        XCTAssertEqual(firstReads, ["recordings/\(id)/meta.json"])

        await kv.forgetReads()
        let second = try await store.list()
        XCTAssertEqual(second.first?.meta.title, "第一回")
        let secondReads = await kv.reads
        XCTAssertEqual(secondReads, [], "Unchanged meta.json ETag must be served from cache without another GET.")

        await kv.seed("recordings/\(id)/meta.json", metaV2)
        let third = try await store.list()
        XCTAssertEqual(third.first?.meta.title, "第一回（改）")
        let thirdReads = await kv.reads
        XCTAssertEqual(thirdReads, ["recordings/\(id)/meta.json"], "A new ETag invalidates the cached meta entry.")

        // Even when GET omits the ETag header (""), the ETag reported by listAll still enables caching.
        let noGetEtagKV = RecordingMemoryKV()
        await noGetEtagKV.setOmitGetEtag(true)
        await noGetEtagKV.seed("recordings/\(id)/meta.json", metaV1)
        await noGetEtagKV.seed("recordings/\(id)/audio.wav", Data([1, 2, 3]))
        let fallbackStore = BookSyncRecordingBackup(transport: noGetEtagKV)
        _ = try await fallbackStore.list()
        await noGetEtagKV.forgetReads()
        let cachedAfterEmptyGetEtag = try await fallbackStore.list()
        XCTAssertEqual(cachedAfterEmptyGetEtag.first?.meta.title, "第一回")
        let fallbackReads = await noGetEtagKV.reads
        XCTAssertEqual(fallbackReads, [], "Empty GET ETag must fall back to the listing ETag for caching.")

        XCTAssertTrue(RecordingBackupError.tooLarge.errorDescription?.contains("250 MB") == true)

        // Switching scope during an in-flight upload must clear activity so the new scope is not blocked.
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("lib"))
        let added = try await library.importAudio(from: source)
        let slowStore = HangingBackupStore()
        let fastKV = RecordingMemoryKV()
        let fastStore = BookSyncRecordingBackup(transport: fastKV)
        let scope = Box("slow")
        let backups = LocalPodcastBackups(library: library) {
            scope.value == "slow" ? (slowStore, .iCloud, "slow") : (fastStore, .library, "fast")
        }
        backups.upload(added.id)
        for _ in 0..<200 {
            if await slowStore.started { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(backups.activity[added.id])

        scope.value = "fast"
        backups.upload(added.id)
        try await settle(backups)
        XCTAssertEqual(backups.status(added.id), .backedUp, "Switching scopes must allow uploading in the new scope right away.")
        await slowStore.release()
    }

    @MainActor func testPodcastStatisticsSeparateLessonsAndOriginalsAndExcludeHiddenPauses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = PodcastFiles(root: root)
        let config = HttpSyncConfig(baseURL: "https://fixture.test", token: "fixture")
        let account = PodcastRules.account(baseURL: config.baseURL, token: config.token)
        let id = String(repeating: "c", count: 64)
        let episode = PodcastEpisode(id: id, title: "Studying", publishedAt: "", durationSeconds: 60,
                                     status: "ready", lessonDurationSeconds: 60)
        files.validatedAccount = account
        let audio = Self.silentWAV(seconds: 60)
        try audio.write(to: XCTUnwrap(files.audio(account: account, id: id)))
        try audio.write(to: XCTUnwrap(files.originalAudio(account: account, id: id)))
        let text = "Transcript text never belongs in the journal"
        let transcript = PodcastTranscript(episode: id, duration: 60, lines: [.init(start: 0, end: 60, text: text)])
        try PodcastRules.encoder().encode(transcript).write(to: XCTUnwrap(files.transcript(account: account, id: id)))
        let store = PodcastStore(files: files, configuration: { config })
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        let tracker = PodcastStudy(root: root.appendingPathComponent("Study"), defaults: defaults)
        let playback = PodcastPlayback(store: store, study: tracker)
        defer { playback.stop() }
        let view = UUID()
        playback.setStudyVisible(true, view: view)
        playback.prepareOriginal(episode)
        for _ in 0..<200 where playback.currentStudyCue == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(playback.currentStudyCue?.id, transcript.studyCue(0)?.id)
        let original = try XCTUnwrap(tracker.currentID)
        let cue = try XCTUnwrap(transcript.studyCue(0))
        let popup = try XCTUnwrap(PodcastPopupStudy(playback: playback, cue: cue))
        XCTAssertEqual(popup, PodcastPopupStudy(playback: playback, cue: cue))
        playback.recordStudyEvent(.wordTap, cue: transcript.studyCue(0), source: "transcript")
        playback.recordStudyEvent(.lookupResult, source: "transcript", value: 1)
        playback.seek(to: 15)
        playback.setStudyVisible(false, view: view)
        popup(.cardSent, "mobile")
        let before = try await tracker.study.episodes.summaries()
        try await Task.sleep(for: .milliseconds(100))
        playback.recordStudyEvent(.wordTap, source: "hidden")
        let after = try await tracker.study.episodes.summaries()
        XCTAssertEqual(before.first?.metrics, after.first?.metrics)
        playback.seek(to: 10)
        let remote = try await tracker.study.episodes.summaries()
        XCTAssertEqual(remote.first?.metrics.paused, after.first?.metrics.paused)
        playback.setStudyVisible(true, view: view)
        playback.recordStudyEvent(.subtitleJump, cue: cue, source: "transcriptReplay")
        tracker.setViewingStatistics(true)
        playback.recordStudyEvent(.wordTap, source: "statistics")
        tracker.setViewingStatistics(false)
        playback.recordStudyEvent(.translationView, source: "english")
        playback.play(episode)
        XCTAssertNil(playback.currentStudyCue, "A generated lesson must not inherit the original recording’s timeline")
        playback.pause()
        popup(.cardSent, "mobile")
        let lesson = try XCTUnwrap(tracker.currentID)
        XCTAssertNotEqual(lesson, original)
        playback.stop()
        let results = try await tracker.study.episodes.summaries()
        XCTAssertEqual(results.count, 2)
        let row = try XCTUnwrap(results.first { $0.id == original })
        XCTAssertEqual(row.metrics.wordTaps, 1)
        XCTAssertEqual(row.metrics.lookups, 1)
        XCTAssertEqual(row.metrics.translations, 1)
        XCTAssertEqual(row.metrics.cards, 1)
        XCTAssertEqual(row.metrics.seeks, 2, "Count direct and lock-screen seeks, never a playhead restore")
        XCTAssertEqual(row.metrics.replays, 1)
        XCTAssertEqual(row.metrics.watched, 0)
        XCTAssertEqual(results.first { $0.id == lesson }?.metrics.wordTaps, 0)
        XCTAssertEqual(results.first { $0.id == lesson }?.metrics.cards, 0)
        XCTAssertEqual(tracker.study.lifetime.lookups, 1)
        XCTAssertEqual(tracker.study.lifetime.translations, 1)
        let url = try await tracker.study.episodes.export()
        let export = try String(contentsOf: url, encoding: .utf8)
        for raw in [text, id, account, config.token, config.baseURL] { XCTAssertFalse(export.contains(raw)) }
    }

    @MainActor func testPodcastStatisticsPickUpTranscriptSavedDuringPlayback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("transcribing.wav")
        try Self.silentWAV(seconds: 20).write(to: source)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("Library"))
        let added = try await library.importAudio(from: source)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        let tracker = PodcastStudy(root: root.appendingPathComponent("Study"), defaults: defaults)
        let playback = PodcastPlayback(store: library, study: tracker)
        defer { playback.stop() }
        playback.resumeOriginal(added.episode)
        for _ in 0..<400 where playback.position < 0.4 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(playback.audioIsAdvancing)
        XCTAssertNil(playback.currentStudyCue)
        let session = try XCTUnwrap(playback.studyItem?.session)
        let transcript = PodcastTranscript(episode: added.id, duration: 20, lines: [
            .init(start: 0, end: 20, text: "Current line")
        ])
        try library.saveTranscript(transcript, id: added.id)
        XCTAssertEqual(playback.currentStudyCue?.id, transcript.studyCue(0)?.id)
        for _ in 0..<100 where tracker.study.lifetime.cues == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(tracker.study.lifetime.cues, 1)
        playback.pause()
        var replacement = transcript
        replacement.lines[0].end = 18
        try library.saveTranscript(replacement, id: added.id)
        XCTAssertEqual(playback.currentStudyCue?.id, replacement.studyCue(0)?.id)
        XCTAssertThrowsError(try library.saveTranscript(PodcastTranscript(), id: added.id))
        XCTAssertEqual(playback.currentStudyCue?.id, replacement.studyCue(0)?.id)
        XCTAssertEqual(playback.studyItem?.session, session)
        XCTAssertFalse(playback.playing)
    }

    @MainActor func testPodcastLibraryPlaybackTracksUnopenedTranscriptAndPauseSources() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("library-play.wav")
        try Self.silentWAV(seconds: 20).write(to: source)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("Library"))
        let added = try await library.importAudio(from: source)
        let transcript = PodcastTranscript(episode: added.id, duration: 20, lines: [
            .init(start: 0, end: 5, text: "First private line"),
            .init(start: 5, end: 20, text: "Second private line")
        ])
        try library.saveTranscript(transcript, id: added.id)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        let tracker = PodcastStudy(root: root.appendingPathComponent("Study"), defaults: defaults)
        let playback = PodcastPlayback(store: library, study: tracker)
        defer { playback.stop() }
        let controls = UUID()
        playback.setStudyVisible(true, view: controls)
        playback.resumeOriginal(added.episode)
        for _ in 0..<400 where tracker.study.lifetime.cues == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(tracker.study.lifetime.cues, 1)
        XCTAssertEqual(playback.currentStudyCue?.id, transcript.studyCue(0)?.id)
        playback.setStudyVisible(false, view: controls)
        playback.seek(to: 8)
        for _ in 0..<400 where tracker.study.lifetime.cues < 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(tracker.study.lifetime.cues, 2)
        XCTAssertEqual(playback.currentStudyCue?.id, transcript.studyCue(1)?.id)
        playback.pause()
        playback.setStudyVisible(true, view: controls)
        playback.toggle()
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        for _ in 0..<100 where playback.playing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(playback.playing)
        playback.toggle()
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        for _ in 0..<100 where playback.playing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(playback.playing)
        playback.toggle()
        let handoff = UUID()
        LongFormAudioCoordinator.shared.begin(owner: handoff) {}
        LongFormAudioCoordinator.shared.end(owner: handoff)
        XCTAssertFalse(playback.playing)
        playback.stop()
        XCTAssertNil(playback.currentStudyCue)
        let results = try await tracker.study.episodes.summaries()
        XCTAssertEqual(results.first?.metrics.cues, 2)
        XCTAssertEqual(results.first?.metrics.pauses, 4)
        let url = try await tracker.study.episodes.export()
        let export = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(export.contains("private line"))
        let sources = try export.split(separator: "\n").compactMap { line -> String? in
            let row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            guard let data = row?["data"] as? [String: Any], data["kind"] as? String == "pauseRequest" else { return nil }
            return data["source"] as? String
        }
        XCTAssertEqual(sources, ["transport", "interruption", "routeLoss", "otherMedia"])
    }

    @MainActor func testPodcastStatisticsTrackBackgroundAudioAndFreezeAtCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("activity.wav")
        try Self.silentWAV(seconds: 20).write(to: source)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("Library"))
        let added = try await library.importAudio(from: source)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        let tracker = PodcastStudy(root: root.appendingPathComponent("Study"), defaults: defaults)
        let playback = PodcastPlayback(store: library, study: tracker)
        defer { playback.stop() }
        let view = UUID()
        playback.setStudyVisible(true, view: view)
        playback.prepareOriginal(added.episode)
        playback.setStudyTranscript(PodcastTranscript(episode: added.id, duration: 20, lines: [
            .init(start: 0, end: 20, text: "test")
        ]))
        playback.toggle()
        for _ in 0..<400 where playback.position < 0.4 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(playback.playing)
        playback.setStudyVisible(false, view: view)
        let foreground = try await tracker.study.episodes.summaries()
        let start = playback.position
        for _ in 0..<400 where playback.position < start + 0.6 { try await Task.sleep(for: .milliseconds(20)) }
        playback.pause()
        let background = try await tracker.study.episodes.summaries()
        let measured = try XCTUnwrap(background.first?.metrics)
        XCTAssertGreaterThan(measured.watched, (foreground.first?.metrics.watched ?? 0) + 0.2)
        XCTAssertEqual(measured.cues, 1)
        XCTAssertEqual(measured.pauses, 1)
        playback.setStudyVisible(true, view: view)
        playback.playOriginal(added.episode, from: 19.5)
        for _ in 0..<400 where playback.playing { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(playback.playing)
        let completed = try await tracker.study.episodes.summaries()
        let first = try XCTUnwrap(completed.first?.firstCompletionElapsed)
        XCTAssertLessThan(first, 12, "Skipping ahead must never count the intervening audio")
        playback.recordStudyEvent(.input, source: "touch")
        XCTAssertFalse(tracker.study.episodes.hasSession)
        playback.recordStudyEvent(.wordTap, source: "transcript")
        playback.pauseForTranscript()
        playback.recordStudyEvent(.lookupResult, source: "transcript", value: 1)
        playback.stop()
        let studied = try await tracker.study.episodes.summaries()
        XCTAssertEqual(studied.first?.firstCompletionElapsed, first)
        XCTAssertEqual(studied.first?.metrics.completions, 1)
        XCTAssertEqual(studied.first?.metrics.wordTaps, 1)
        XCTAssertEqual(studied.first?.metrics.lookups, 1)
    }

    func testLocalPodcastImportPairsByNameAndBookSyncExportID() {
        let files = ["02 River.vtt", "01 Sky.wav", "df9012345678-transcript.json", "02 River.wav",
                     "ab0012345678-original.mp3", "01 SKY.SRT", "df9012345678-original.mp3",
                     "ab0012345678-transcript.json"].map { URL(fileURLWithPath: $0) }
        let batch = LocalPodcastImport(files)
        XCTAssertEqual(batch.recordings.map(\.audio), [files[1], files[3], files[4], files[6]])
        XCTAssertEqual(batch.recordings.compactMap(\.transcript), [files[5], files[0], files[7], files[2]])
        XCTAssertTrue(batch.unmatched.isEmpty)
        XCTAssertEqual(LocalPodcastImport([files[1], files[0]]).recordings.first?.transcript, files[0])
    }

    func testLocalPodcastImportNeverGuessesBetweenDuplicates() {
        let files = ["ep.m4a", "ep.srt", "ep.vtt", "ep.mp3", "other.wav", "missing.json"]
            .map { URL(fileURLWithPath: $0) }
        for batch in [LocalPodcastImport(files), LocalPodcastImport(Array(files.prefix(3))),
                      LocalPodcastImport([files[0], files[1], files[3]])] {
            XCTAssertTrue(batch.recordings.allSatisfy { $0.transcript == nil })
            XCTAssertTrue(batch.unmatched.contains(files[1]))
        }
        XCTAssertEqual(LocalPodcastImport([files[1]]).unmatched, [files[1]])
        XCTAssertTrue(LocalPodcastImport([files[0]]).unmatched.isEmpty)
    }

    @MainActor func testLocalPodcastFilesRoundTripAndReplaceWithoutLosingPosition() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("test.wav")
        let wave = Self.silentWAV(seconds: 10)
        try wave.write(to: source)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("library"))
        let episode = try await library.importAudio(from: source)
        let audio = try XCTUnwrap(library.audioURL(episode.id))
        let srt = root.appendingPathComponent("test.srt")
        try "1\r\n00:00:00,000 --> 00:00:03,001\r\n朝です。\r\n\r\n2\r\n00:00:03,001 --> 00:00:10,200\r\n昼です。"
            .write(to: srt, atomically: true, encoding: .utf8)
        let first = try await LocalTranscriptImport.read(srt, for: episode, audio: audio)
        try library.installTranscript(first)
        XCTAssertEqual(first.transcript.lines.map(\.text), ["朝です。", "昼です。"])
        XCTAssertEqual(first.transcript.line(at: 3), 0)
        XCTAssertEqual(first.transcript.line(at: 3.001), 1)
        XCTAssertEqual(first.transcript.lines.last?.end, 10)
        let firstHash = try XCTUnwrap(library.transcriptHash(episode.id))
        library.savePosition(3.5, account: LocalPodcastLibrary.deviceAccount, id: episode.id, original: true)
        let vtt = root.appendingPathComponent("other.VTT")
        try "WEBVTT\n\n00:00:00.100 --> 00:00:04.050\n駅に着いた。".write(to: vtt, atomically: true, encoding: .utf8)
        let second = try await LocalTranscriptImport.read(vtt, for: episode, audio: audio)
        XCTAssertThrowsError(try library.installTranscript(second))
        XCTAssertEqual(library.transcript(episode.id), first.transcript)
        try library.installTranscript(second, replacing: firstHash)
        XCTAssertEqual(library.transcript(episode.id)?.lines.first?.text, "駅に着いた。")
        XCTAssertEqual(second.transcript.lines.first?.start, 0.1)
        XCTAssertThrowsError(try library.installTranscript(first, replacing: firstHash))
        let secondHash = try XCTUnwrap(library.transcriptHash(episode.id))
        let serverID = String(repeating: "b", count: 64)
        let server = PodcastTranscript(episode: serverID, duration: 10, lines: [
            .init(start: 0, end: 4, text: "今日は晴れです。", english: "It's sunny.",
                  readings: [SubtitleReading(offset: 0, surface: "今日", reading: "きょう")])
        ])
        let json = root.appendingPathComponent("transcript.json")
        try PodcastRules.encoder().encode(server).write(to: json)
        let final = try await LocalTranscriptImport.read(json, for: episode, audio: audio)
        try library.installTranscript(final, replacing: secondHash)
        XCTAssertEqual(final.transcript.episode, episode.id)
        XCTAssertEqual(final.transcript.lines, server.lines)
        let backup = try XCTUnwrap(library.transcriptForBackup(episode.id))
        XCTAssertNil(PodcastTranscript.parse(data: backup, episodeID: serverID))
        XCTAssertEqual(PodcastTranscript.parse(data: backup, episodeID: episode.id), final.transcript)
        let reopened = LocalPodcastLibrary(root: library.root)
        XCTAssertEqual(reopened.transcript(episode.id), final.transcript)
        XCTAssertEqual(reopened.position(account: LocalPodcastLibrary.deviceAccount, id: episode.id, original: true), 3.5)
        XCTAssertEqual(try Data(contentsOf: audio), wave)
        library.delete(episode.id)
        XCTAssertThrowsError(try library.installTranscript(first))
    }

    @MainActor func testOriginalPlaybackRestoresPositionAgainstActualRecordingLength() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("library"))
        let account = LocalPodcastLibrary.deviceAccount
        let source = root.appendingPathComponent("episode.wav")
        let playback = PodcastPlayback(store: library)
        defer { playback.stop() }
        for (key, estimate, saved, expected) in [("a", 2.0, 3.0, 3.0), ("b", 9.0, 7.0, 0.0), ("c", 5.0, 4.5, 4.5)] {
            let meta = RecordingBackupMeta(id: String(repeating: key, count: 64), title: "Test", addedAt: .now,
                                           durationSeconds: estimate, fileExtension: "wav")
            try Self.silentWAV(seconds: 5).write(to: source)
            let item = try library.restore(meta, audio: source, transcript: nil)
            library.savePosition(saved, account: account, id: item.id, original: true)
            playback.prepareOriginal(item.episode)
            for _ in 0..<500 where playback.seeking || playback.duration != 5 {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(playback.seeking)
            XCTAssertNil(playback.error)
            XCTAssertEqual(playback.duration, 5, accuracy: 0.01)
            XCTAssertEqual(playback.position, expected, accuracy: 0.01, "Stored duration was \(estimate)")
            playback.stop()
            XCTAssertEqual(library.position(account: account, id: item.id, original: true), expected, accuracy: 0.01)
            if key == "a" {
                library.savePosition(saved, account: account, id: item.id, original: true)
                playback.resumeOriginal(item.episode)
                for _ in 0..<100 where playback.position < saved + 0.15 || playback.seeking {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertTrue(playback.playing)
                XCTAssertGreaterThanOrEqual(playback.position, saved + 0.15)
                playback.stop()
            } else if key == "b" {
                library.savePosition(saved, account: account, id: item.id, original: true)
                playback.resumeOriginal(item.episode)
                for _ in 0..<300 where playback.seeking || playback.position < 0.1 || playback.position >= 5 {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertTrue(playback.playing)
                XCTAssertGreaterThan(playback.position, 0)
                XCTAssertLessThan(playback.position, 5)
                playback.stop()
                // A user seek during startup overrides a bookmark beyond EOF.
                library.savePosition(saved, account: account, id: item.id, original: true)
                playback.prepareOriginal(item.episode)
                playback.seek(to: 2)
                for _ in 0..<500 where playback.seeking || playback.duration != 5 {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(playback.position, 2, accuracy: 0.01)
                playback.stop()
            }
        }
    }

    @MainActor func testLocalTranscriptUsesMeasuredAudioDespiteStaleDuration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = LocalPodcastLibrary(root: root.appendingPathComponent("library"))
        let srt = root.appendingPathComponent("timing.srt")
        let staged = root.appendingPathComponent("episode.wav")
        // A recording restored from an older device may have an estimated length.
        for estimate in [2.0, 9.0] {
            let meta = RecordingBackupMeta(id: String(repeating: estimate < 5 ? "a" : "b", count: 64),
                                           title: "Test", addedAt: .now, durationSeconds: estimate, fileExtension: "wav")
            try Self.silentWAV(seconds: 5).write(to: staged)
            let episode = try library.restore(meta, audio: staged, transcript: nil)
            let audio = try XCTUnwrap(library.audioURL(episode.id))
            try "1\n00:00:04,000 --> 00:00:05,000\n空".write(to: srt, atomically: true, encoding: .utf8)
            let parsed = try await LocalTranscriptImport.read(srt, for: episode, audio: audio)
            try library.installTranscript(parsed)
            let saved = try XCTUnwrap(library.transcript(episode.id))
            XCTAssertEqual(saved.duration, 5)
            XCTAssertEqual(saved.lines.last?.end, 5)

            try "1\n00:00:06,000 --> 00:00:07,000\n海".write(to: srt, atomically: true, encoding: .utf8)
            do {
                _ = try await LocalTranscriptImport.read(srt, for: episode, audio: audio)
                XCTFail("A cue beyond the end of the actual recording must be rejected.")
            } catch TranscriptImportError.timing {}
        }
    }

    @MainActor func testAttachTranscriptToRecoveredAudioWithoutDuration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent(String(repeating: "a", count: 64))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = folder.appendingPathComponent("audio.wav")
        try Self.silentWAV(seconds: 5).write(to: audio)
        let library = LocalPodcastLibrary(root: root)
        let episode = try XCTUnwrap(library.episodes.first)
        XCTAssertEqual(episode.durationSeconds, 0)
        let srt = root.appendingPathComponent("timing.srt")
        try "1\n00:00:00,000 --> 00:00:04,000\n空".write(to: srt, atomically: true, encoding: .utf8)
        let parsed = try await LocalTranscriptImport.read(srt, for: episode, audio: audio)
        try library.installTranscript(parsed)
        XCTAssertEqual(library.transcript(episode.id)?.duration, 5)
    }

    func testLocalPodcastRejectsInvalidOrOversizedTranscripts() throws {
        let episode = LocalPodcastEpisode(id: String(repeating: "f", count: 64), title: "Demo",
                                         addedAt: .now, durationSeconds: 5, fileExtension: "wav")
        func decode(_ data: Data, _ name: String = "test.json") throws -> LocalTranscriptImport {
            try LocalTranscriptImport(data: data, filename: name, episode: episode)
        }
        XCTAssertThrowsError(try decode(Data("not timed".utf8), "bad.srt"))
        XCTAssertThrowsError(try decode(Data("WEBVTT\n".utf8), "bad.vtt"))
        XCTAssertThrowsError(try decode(Data("{}".utf8)))
        XCTAssertThrowsError(try decode(Data(count: PodcastTranscript.maximumBytes + 1)))
        let line = PodcastTranscriptLine(start: 1, end: 3, text: "一")
        for candidate in [PodcastTranscript(version: 2, lines: [line]),
                          PodcastTranscript(lines: Array(repeating: line, count: 10_001)),
                          PodcastTranscript(lines: [.init(start: 0, end: 1, text: String(repeating: "あ", count: 2_001))]),
                          PodcastTranscript(lines: [.init(start: 1, end: 99, text: "異なる録音")]),
                          PodcastTranscript(lines: [line, .init(start: 0, end: 1, text: "前")]),
                          PodcastTranscript(lines: [line, .init(start: 4, end: 2, text: "逆")])] {
            let data = try PodcastRules.encoder().encode(candidate)
            XCTAssertThrowsError(try decode(data))
        }
    }

    private static func silentWAV(seconds: Int, sampleRate: Int = 8_000) -> Data {
        let samples = seconds * sampleRate
        var data = Data("RIFF".utf8)
        func u32(_ value: Int) { var n = UInt32(value).littleEndian; withUnsafeBytes(of: &n) { data.append(contentsOf: $0) } }
        func u16(_ value: Int) { var n = UInt16(value).littleEndian; withUnsafeBytes(of: &n) { data.append(contentsOf: $0) } }
        u32(36 + samples * 2); data.append(Data("WAVEfmt ".utf8)); u32(16)
        u16(1); u16(1); u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        data.append(Data("data".utf8)); u32(samples * 2); data.append(Data(count: samples * 2))
        return data
    }
}

/// A library account held in memory. Like the sync server, it reports each body's SHA-256.
private actor RecordingMemoryKV: HttpSyncKvTransport {
    var bodies: [String: Data] = [:]
    var writes: [String] = []
    var reads: [String] = []
    private var downloadHandler: (@MainActor @Sendable () -> Void)?
    func onDownload(_ handler: @escaping @MainActor @Sendable () -> Void) { downloadHandler = handler }
    private var omitGetEtag = false
    private var failure: HttpSyncError?
    private var failingSuffix = ""
    func seed(_ key: String, _ data: Data) { bodies[key] = data }
    func setOmitGetEtag(_ value: Bool) { omitGetEtag = value }
    func forgetWrites() { writes = [] }
    func forgetReads() { reads = [] }
    func fail(_ error: HttpSyncError?, onlyKeysEnding suffix: String = "") { failure = error; failingSuffix = suffix }
    private func check(_ key: String?) throws {
        guard let failure else { return }
        if failingSuffix.isEmpty || key?.hasSuffix(failingSuffix) == true { throw failure }
    }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        try check(key)
        bodies[key] = body; writes.append(key)
        return .init(key: key, lastModified: "2026-12-18T00:00:00Z", etag: RecordingBackupCoding.hash(body), size: body.count)
    }
    func put(key: String, contentType: String, body: Data, condition: HttpSyncKvWriteCondition) async throws -> HttpSyncKvWriteResponse {
        guard bodies[key].map(RecordingBackupCoding.hash) == condition.etag else {
            throw HttpSyncError("Changed", statusCode: 412)
        }
        return try await put(key: key, contentType: contentType, body: body)
    }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse {
        try await put(key: key, contentType: contentType, body: Data(contentsOf: fileURL))
    }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        try check(failingSuffix.isEmpty ? key : nil)
        reads.append(key)
        return bodies[key].map { .init(body: $0, contentType: "application/octet-stream", lastModified: "", etag: omitGetEtag ? "" : RecordingBackupCoding.hash($0)) }
    }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? {
        try check(failingSuffix.isEmpty ? key : nil)
        guard let body = bodies[key] else { return nil }
        try body.write(to: targetURL)
        await downloadHandler?()
        return .init(contentType: "application/octet-stream", lastModified: "", etag: RecordingBackupCoding.hash(body))
    }
    private var shouldPauseListing = false
    private var replacement: (key: String, data: Data)?
    func replaceAfterListing(_ key: String, with data: Data) { replacement = (key, data) }
    private var listing: CheckedContinuation<Void, Never>?
    var listingPaused: Bool { listing != nil }
    func pauseNextListing() { shouldPauseListing = true }
    func resumeListing() { listing?.resume(); listing = nil }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList {
        try check(nil)
        let snapshot = HttpSyncKvList(keys: bodies.filter { $0.key.hasPrefix(prefix ?? "") }
            .map { .init(key: $0.key, lastModified: "", etag: RecordingBackupCoding.hash($0.value), size: $0.value.count) })
        if let replacement { bodies[replacement.key] = replacement.data; self.replacement = nil }
        if shouldPauseListing {
            shouldPauseListing = false
            await withCheckedContinuation { listing = $0 }
        }
        return snapshot
    }
    func delete(key: String) async throws {
        try check(key)
        bodies[key] = nil; writes.append("delete " + key)
    }
    private var incomingDelete: (key: String, data: Data)?
    func replaceBeforeDelete(_ key: String, with data: Data) { incomingDelete = (key, data) }
    func delete(key: String, ifMatch etag: String) async throws {
        try check(key)
        if let incomingDelete, incomingDelete.key == key {
            bodies[key] = incomingDelete.data
            self.incomingDelete = nil
        }
        guard bodies[key].map(RecordingBackupCoding.hash) == etag else {
            throw HttpSyncError("Changed", statusCode: 412)
        }
        bodies[key] = nil; writes.append("delete " + key)
    }
}

@MainActor private final class Box<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

private actor CancelRetryTestTranscriber: PodcastTranscribing {
    nonisolated var isSupported: Bool { true }
    var firstStarted = false
    var attempts = 0
    private var firstWaiter: CheckedContinuation<Void, Never>?
    private var firstProgress: (@Sendable (SpeechTranscriptionStage) -> Void)?
    private var firstReleased = false

    func isModelInstalled() async -> Bool { true }
    func emitLateProgressFromFirst(_ fraction: Double) {
        firstProgress?(.transcribing(fraction))
    }
    func releaseFirst() {
        firstReleased = true
        firstWaiter?.resume()
        firstWaiter = nil
    }
    func transcribe(audio: URL, progress: @escaping @Sendable (SpeechTranscriptionStage) -> Void) async throws -> SpeechTranscription {
        attempts += 1
        if attempts == 1 {
            firstStarted = true
            firstProgress = progress
            if !firstReleased {
                await withCheckedContinuation { continuation in firstWaiter = continuation }
            }
            throw CancellationError()
        }
        return SpeechTranscription(lines: [.init(start: 0, end: 1.5, text: "再試行成功。", english: nil)], duration: 3)
    }
}

private actor HangingBackupStore: RecordingBackupStore {
    var started = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
    func list() async throws -> [RecordingBackupEntry] { [] }
    func upload(_ upload: RecordingBackupUpload, replacing existing: RecordingBackupEntry?,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        started = true
        if !released {
            await withCheckedContinuation { continuation in waiter = continuation }
        }
        try Task.checkCancellation()
    }
    func download(_ entry: RecordingBackupEntry, audioTo destination: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> Data? { nil }
    func transcript(_ entry: RecordingBackupEntry) async throws -> Data? { nil }
    func delete(_ entry: RecordingBackupEntry) async throws {}
}
