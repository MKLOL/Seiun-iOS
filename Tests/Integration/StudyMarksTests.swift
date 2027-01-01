// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ViewerCore
import XCTest
@testable import Sui_Manga

nonisolated final class StudyMarksTests: XCTestCase {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func subtitle(movie: String = "film", track: String = "ja", ordinal: Int = 0,
                          delay: Double = -0.5, duration: Double? = 100,
                          audio: VideoSentenceTrack? = nil) -> StudySubtitle {
        let cue = SubtitleCue(start: 2, end: 4, text: "今日も学校へ行く", ordinal: ordinal,
                              readings: [SubtitleReading(offset: 0, surface: "今日", reading: "きょう")])
        let geometry = StudyFrameGeometry(VideoDisplayGeometry(pixels: CGSize(width: 1280, height: 720)))
        return StudySubtitle(movieID: movie, title: "Film", fingerprint: track, cue: cue,
                             markdown: "School again.\n\n**今日**", delay: delay, duration: duration,
                             audioTrack: audio, geometry: geometry, crop: .full.zoomed(1.25))
    }

    private var today: StudyWordMatch { .init(expression: "今日", reading: "きょう", matched: "今日", offset: 0) }
    private var school: StudyWordMatch { .init(expression: "学校", reading: "がっこう", matched: "学校", offset: 3) }

    @MainActor func testUnavailableDurableRootCannotPromiseBookmarksOrPendingSubmissions() async {
        let store = StudyMarks(root: nil)
        store.enqueue(today, for: subtitle())
        store.toggleLesson(subtitle())
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertNotNil(store.storageError)
        XCTAssertEqual(store.notice, store.storageError)
        await store.runBatch(only: [UUID()], while: { true }) { _, _ in
            XCTFail("Never prepare or send without durable storage")
            return { MinedCard() }
        }
        XCTAssertNil(store.summary)
    }

    @MainActor func testSavedWordHighlightsOnlyTheReviewedOccurrenceAndEscapesSurroundingHTML() throws {
        let sentence = "🐈<生&生>"
        let word = StudyWordMatch(expression: "生", reading: "せい", matched: "生", offset: 5)
        let range = try XCTUnwrap(word.displayRange(in: sentence))
        XCTAssertEqual(MiningContext.highlighted("生", in: sentence, at: range), "🐈&lt;生&amp;<b>生</b>&gt;")
        XCTAssertEqual(MiningContext.highlighted("生", in: sentence), "🐈&lt;<b>生</b>&amp;<b>生</b>&gt;")
        XCTAssertEqual(MiningContext.highlighted("生", in: sentence, at: NSRange(location: 0, length: 1)),
                       "🐈&lt;生&amp;生&gt;")
    }

    func testSavedStudySearchMatchesLocalFieldsAndPreservesTheTabAndOrder() {
        let lesson = StudyMark(id: UUID(), subtitle: subtitle(), word: nil)
        let word = StudyMark(id: UUID(), subtitle: subtitle(ordinal: 1), word: school)
        let other = StudyMark(id: UUID(), subtitle: subtitle(ordinal: 2), word: today)
        let items = [word, lesson, other]
        func results(_ query: String, words: Bool = true) -> SavedStudyResults {
            SavedStudyResults(items: items, search: query, showWords: words, eligible: [word.id, other.id], checked: [])
        }
        for query in ["  ", "\n fILm ", "も学校", "AGAIN.", "きょう"] {
            let found = results(query)
            XCTAssertEqual(found.rows.map(\.id), [word.id, other.id])
            XCTAssertEqual(found.wordCount, 2)
            XCTAssertEqual(found.lessonCount, 1)
            XCTAssertEqual(results(query, words: false).rows.map(\.id), [lesson.id])
        }
        XCTAssertEqual(results("がっこう").rows.map(\.id), [word.id])
        XCTAssertTrue(results("がっこう", words: false).rows.isEmpty)
        XCTAssertTrue(results("missing").rows.isEmpty)
    }

    @MainActor func testSavedStudySearchExcludesHiddenAndUncertainWordsFromExport() async throws {
        let store = StudyMarks(root: try makeRoot())
        store.enqueue(today, for: subtitle(movie: "a"))
        let hidden = try XCTUnwrap(store.items.first)
        store.enqueue(school, for: subtitle(movie: "b"))
        let chosen = try XCTUnwrap(store.items.first)
        store.enqueue(school, for: subtitle(movie: "c"))
        let uncertain = try XCTUnwrap(store.items.first)
        await store.runBatch(only: [uncertain.id], while: { true }) { _, _ in
            { MinedCard(studySubmissionUncertain: true) }
        }
        store.toggleLesson(subtitle())
        var checked: Set<UUID> = [hidden.id]
        func results(_ search: String) -> SavedStudyResults {
            SavedStudyResults(items: store.items, search: search, showWords: true,
                              eligible: store.readyIDs, checked: checked)
        }
        let filtered = results("がっこう")
        XCTAssertEqual(filtered.wordCount, 2)
        XCTAssertEqual(filtered.eligible, [chosen.id])
        XCTAssertTrue(filtered.selected.isEmpty)
        XCTAssertEqual(filtered.hiddenChecks, 1)
        checked = filtered.togglingAll(in: checked)
        XCTAssertEqual(checked, [chosen.id, hidden.id])
        XCTAssertEqual(results("がっこう").togglingAll(in: checked), [hidden.id])
        XCTAssertEqual(results("no results").togglingAll(in: checked), checked)
        XCTAssertTrue(results("no results").selected.isEmpty)
        XCTAssertEqual(results("").selected, checked)
        let selected = results("がっこう").selected
        XCTAssertEqual(selected, [chosen.id])
        var sent = [UUID]()
        await store.runBatch(only: selected, while: { true }) { item, _ in
            { sent.append(item.id); return MinedCard(status: .added) }
        }
        XCTAssertEqual(sent, [chosen.id])
        XCTAssertEqual(store.readyIDs, [hidden.id])
        XCTAssertTrue(store.items.contains { $0.id == uncertain.id && $0.needsReview })
        XCTAssertTrue(results("がっこう").selected.isEmpty)
    }

    func testSavedStudyReplayRequiresTheOpenMovieExactTrackAndCue() throws {
        let track = try SubtitleTrack(data: Data("1\n00:00:02,000 --> 00:00:04,000\n学校\n".utf8), filename: "ja.srt")
        let cue = try XCTUnwrap(track.cues.first)
        let source = subtitle()
        let line = StudySubtitle(movieID: source.movieID, title: source.title, fingerprint: track.fingerprint,
            cue: cue, markdown: nil, delay: -0.5, duration: 100, audioTrack: nil, geometry: source.geometry, crop: source.crop)
        XCTAssertEqual(line.start, 1.5)
        XCTAssertEqual(cue.studyReplayTime(delay: -3, duration: 100), 0)
        XCTAssertEqual(cue.studyReplayTime(delay: 5, duration: 0), 7)
        XCTAssertEqual(cue.studyReplayTime(delay: 97.99, duration: 100), 99.9)
        XCTAssertNil(cue.studyReplayTime(delay: .nan, duration: 100))
        XCTAssertNil(line.replayCue(movie: "film", track: track, delay: -4, duration: 100))
        XCTAssertNil(line.replayCue(movie: "film", track: track, delay: 98, duration: 100))
        XCTAssertEqual(line.replayCue(movie: "film", track: track, delay: -3, duration: 100), cue)
        XCTAssertEqual(line.replayCue(movie: "film", track: track, delay: 97, duration: 100), cue)
        XCTAssertEqual(line.replayCue(movie: "film", track: track, delay: 0, duration: 100)?.start, 2, "The player will add the current delay")
        XCTAssertNil(line.replayCue(movie: nil, track: track, delay: 0, duration: 100))
        XCTAssertNil(line.replayCue(movie: "other", track: track, delay: 0, duration: 100))
        XCTAssertNil(line.replayCue(movie: "film", track: nil, delay: 0, duration: 100))
        let replacement = try SubtitleTrack(data: Data("1\n00:00:02,000 --> 00:00:04,000\n学校\n\n2\n00:00:06,000 --> 00:00:07,000\n今日\n".utf8),
                                            filename: "ja.srt")
        XCTAssertEqual(replacement.cues.first?.id, cue.id)
        XCTAssertNil(line.replayCue(movie: "film", track: replacement, delay: 0, duration: 100))
        XCTAssertNil(subtitle(track: track.fingerprint).replayCue(movie: "film", track: track, delay: 0, duration: 100))
    }

    @MainActor func testRewritesKeepOrderAndLaterSuccessfulWriteClearsTransientError() throws {
        let root = try makeRoot()
        let store = StudyMarks(root: root)
        var first = subtitle()
        first.markdown = nil
        store.enqueue(today, for: first)
        store.enqueue(school, for: subtitle(ordinal: 1))
        let original = store.items.map(\.id)
        let folder = root.appendingPathComponent("StudyMarks")
        let moved = root.appendingPathComponent("Moved")
        try FileManager.default.moveItem(at: folder, to: moved)
        try Data().write(to: folder)
        store.fillTranslations(movieID: first.movieID, fingerprint: first.fingerprint, lines: [first.cue.id: "Later"])
        XCTAssertNotNil(store.storageError)
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: moved, to: folder)
        store.fillTranslations(movieID: first.movieID, fingerprint: first.fingerprint, lines: [first.cue.id: "Later"])
        XCTAssertNil(store.storageError)
        XCTAssertEqual(StudyMarks(root: root).items.map(\.id), original)
    }

    @MainActor func testParentCancellationStopsPreparationAndRetainsSelection() async throws {
        let store = StudyMarks(root: try makeRoot())
        store.enqueue(today, for: subtitle())
        var preparing = false
        let task = Task {
            await store.runBatch(only: store.readyIDs, while: { true }) { _, _ in
                preparing = true
                try await Task.sleep(for: .seconds(2))
                XCTFail("Parent cancellation must cancel preparation")
                return { MinedCard() }
            }
        }
        while !preparing { await Task.yield() }
        task.cancel()
        await task.value
        XCTAssertFalse(store.running)
        XCTAssertTrue(store.problems.isEmpty)
        XCTAssertEqual(store.readyCount, 1)
    }

    @MainActor func testSelectionSurvivesInFlightUploadFailureButExcludesUncertainSubmission() async throws {
        let root = try makeRoot()
        let store = StudyMarks(root: root)
        store.enqueue(today, for: subtitle())
        let id = try XCTUnwrap(store.readyIDs.first)
        var checked = store.readyIDs
        var reachable = true
        await store.runBatch(only: checked, while: { reachable }) { _, _ in
            {
                XCTAssertFalse(store.readyIDs.contains(id), "Pending sends must never be resubmitted")
                XCTAssertEqual(store.sendingID, id)
                checked.formIntersection(store.selectionIDs)
                XCTAssertTrue(checked.contains(id))
                reachable = false
                return MinedCard(pictureFailed: true, studyMediaFailed: true)
            }
        }
        checked.formIntersection(store.selectionIDs)
        XCTAssertNil(store.sendingID)
        XCTAssertEqual(checked, [id])
        XCTAssertEqual(StudyMarks(root: root).readyIDs, [id])
        XCTAssertNotNil(store.problems[id])

        reachable = true
        await store.runBatch(only: checked, while: { reachable }) { _, _ in
            {
                checked.formIntersection(store.selectionIDs)
                return MinedCard(studySubmissionUncertain: true)
            }
        }
        checked.formIntersection(store.selectionIDs)
        XCTAssertNil(store.sendingID)
        XCTAssertTrue(checked.isEmpty)
        XCTAssertTrue(StudyMarks(root: root).selectionIDs.isEmpty)
        store.allowRetry(try XCTUnwrap(store.items.first))
        XCTAssertEqual(store.selectionIDs, [id])
        XCTAssertTrue(checked.isEmpty, "An uncertain submission needs an explicit new selection")
    }

    @MainActor func testChangedDestinationDuringSendLeavesWordWithoutFalseFailure() async throws {
        let store = StudyMarks(root: try makeRoot())
        store.enqueue(today, for: subtitle())
        var current = true
        await store.runBatch(only: store.readyIDs, while: { current }) { _, _ in
            { current = false; return MinedCard() }
        }
        XCTAssertTrue(store.problems.isEmpty)
        XCTAssertEqual(store.readyCount, 1)
    }

    @MainActor func testReviewIsReadOnlyUntilConfirmedAndDeduplicates() async throws {
        let root = try makeRoot()
        let store = StudyMarks(root: root), review = StudyWordReview()
        let line = subtitle(), word = today
        await review.begin(line, marks: store) { (word, "today") }.value
        XCTAssertEqual(review.candidate?.word, word)
        XCTAssertEqual(review.candidate?.meaning, "today")
        XCTAssertTrue(store.items.isEmpty)
        review.cancel()
        XCTAssertFalse(review.isPresenting)
        XCTAssertTrue(StudyMarks(root: root).items.isEmpty)

        await review.begin(line, marks: store) { (word, "today") }.value
        let choice = try XCTUnwrap(review.candidate)
        XCTAssertEqual(choice.subtitle.cue, line.cue)
        store.enqueue(choice.word, for: choice.subtitle)
        review.cancel()
        await review.begin(line, marks: store) { (word, "today") }.value
        XCTAssertTrue(review.showingWord)
        XCTAssertNil(review.candidate)
        XCTAssertEqual(review.preview?.row.meaning, "today")
        review.cancel()
        XCTAssertFalse(review.isPresenting)
        XCTAssertEqual(StudyMarks(root: root).items.compactMap(\.word), [word])
    }

    @MainActor func testSupersededOrDismissedLookupCannotPresent() async throws {
        let store = StudyMarks(root: try makeRoot()), review = StudyWordReview()
        let old = today, new = school, line = subtitle(ordinal: 1)
        let first = review.begin(subtitle(), marks: store) { await Task.yield(); return (old, "today") }
        let last = review.begin(line, marks: store) { (new, "school") }
        await first.value
        await last.value
        XCTAssertEqual(review.candidate?.word, new)
        XCTAssertEqual(review.candidate?.subtitle.cue.id, line.cue.id)
        let cancelled = review.begin(line, marks: store) { (new, "school") }
        review.cancel()
        await cancelled.value
        XCTAssertFalse(review.isPresenting)
        XCTAssertTrue(store.items.isEmpty)
    }

    @MainActor func testEmptyAndRemovedSelectionsDoNotExport() async throws {
        let store = StudyMarks(root: try makeRoot())
        let line = subtitle()
        store.enqueue(today, for: line)
        let stale = try XCTUnwrap(store.items.first)
        XCTAssertTrue(store.remove(stale))
        store.enqueue(today, for: line)
        XCTAssertFalse(store.remove(stale))
        XCTAssertNil(store.storageError)
        for ids in [Set<UUID>(), [stale.id]] {
            await store.runBatch(only: ids, while: { true }) { _, _ in
                XCTFail("A stale selection must not send a newly queued copy")
                return { MinedCard() }
            }
        }
        XCTAssertEqual(store.readyCount, 1)
    }

    @MainActor func testOnlySelectedEligibleWordsReachMediaAndSend() async throws {
        let root = try makeRoot()
        let store = StudyMarks(root: root)
        let line = subtitle()
        store.enqueue(today, for: subtitle(ordinal: 1))
        let held = try XCTUnwrap(store.items.first)
        await store.runBatch(only: [held.id], while: { true }) { _, _ in
            { MinedCard(status: .unconfirmed, studySubmissionUncertain: true) }
        }
        store.toggleLesson(line)
        let bookmark = try XCTUnwrap(store.items.first { $0.word == nil })
        store.enqueue(today, for: line)
        let chosen = try XCTUnwrap(store.readyIDs.first)
        let ids: Set<UUID> = [chosen, held.id, bookmark.id, UUID()]
        store.enqueue(school, for: line)
        var prepared = [UUID](), sent = [UUID]()
        await store.runBatch(only: ids, while: { true }) { mark, _ in
            prepared.append(mark.id)
            return { sent.append(mark.id); return MinedCard(status: .added) }
        }
        XCTAssertEqual(prepared, [chosen])
        XCTAssertEqual(sent, [chosen])
        XCTAssertEqual(store.summary, "Added 1 of 1 selected to Anki. 2 still in queue.")
        let saved = StudyMarks(root: root)
        XCTAssertEqual(saved.items.count, 3)
        XCTAssertEqual(saved.readyCount, 1)
        XCTAssertTrue(saved.contains(school, for: line))
        XCTAssertTrue(saved.items.first { $0.id == held.id }?.needsReview == true)
        XCTAssertTrue(saved.items.contains { $0.id == bookmark.id })
    }

    @MainActor func testBookmarkAndWordPersistIndependentOfEachOtherAndPlayback() throws {
        let root = try makeRoot()
        let audio = try JSONDecoder().decode(VideoSentenceTrack.self, from: Data(#"{"index":1,"count":3,"codec":42}"#.utf8))
        let line = subtitle(audio: audio)
        let store = StudyMarks(root: root)
        store.toggleLesson(line)
        store.enqueue(school, for: line)
        let loaded = StudyMarks(root: root)
        let entries = loaded.marks(movieID: line.movieID, fingerprint: line.fingerprint, cueID: line.cue.id)
        XCTAssertEqual(Set(entries.map(\.id)), Set(store.items.map(\.id)))
        let saved = try XCTUnwrap(entries.first { $0.word == nil }?.subtitle)
        XCTAssertEqual(saved.cue, line.cue)
        XCTAssertEqual(saved.markdown, line.markdown)
        XCTAssertEqual(saved.text, line.cue.text)
        XCTAssertEqual(saved.tokens.first?.reading, "きょう")
        XCTAssertEqual(saved.audioTrack, audio)
        XCTAssertEqual(saved.crop, line.crop)
        XCTAssertEqual(saved.delay, -0.5)
        XCTAssertEqual(saved.duration, 100)
        XCTAssertEqual(saved.frameTime, 2.5)
        loaded.toggleLesson(line)
        let remaining = StudyMarks(root: root)
        XCTAssertEqual(remaining.items.count, 1)
        XCTAssertEqual(remaining.items.first?.word, school)
    }

    func testFrameUsesSignedSubtitleDelayAndOnlyVisibleInterval() {
        XCTAssertEqual(subtitle(delay: 5, duration: nil).frameTime, 8)
        XCTAssertEqual(subtitle(delay: -3).start, 0)
        XCTAssertEqual(subtitle(delay: -3).frameTime, 0.5)
        XCTAssertEqual(subtitle(delay: 1, duration: 4).frameTime, 3.5)
        XCTAssertNil(subtitle(delay: -4).frameTime)
        XCTAssertNil(subtitle(delay: 5, duration: 7).frameTime)
    }

    func testAnkiTimingRejectsOutsideAndOverlongCuesButKeepsPartialLines() throws {
        XCTAssertNil(subtitle(delay: -5).exportTiming)
        XCTAssertNil(subtitle(delay: 98).exportTiming)
        XCTAssertEqual(subtitle(delay: -3).exportTiming?.frame, 0.5)
        XCTAssertEqual(subtitle(delay: 97).exportTiming?.frame, 99.5)
        XCTAssertEqual(subtitle(delay: 5, duration: nil).exportTiming?.frame, 8)
        let line = subtitle()
        let long = StudySubtitle(movieID: line.movieID, title: line.title, fingerprint: line.fingerprint,
            cue: SubtitleCue(start: 5, end: 66, text: "学校"), markdown: nil, delay: 0, duration: 100,
            audioTrack: nil, geometry: line.geometry, crop: line.crop)
        XCTAssertNotNil(long.frameTime)
        XCTAssertNil(long.exportTiming)
        XCTAssertTrue(try XCTUnwrap(long.timingIssue).contains("60"))
    }

    @MainActor func testInvalidTimingAllowsBookmarksButNoReviewOrQueue() async throws {
        let store = StudyMarks(root: try makeRoot()), review = StudyWordReview()
        let line = subtitle(delay: -5), word = today
        store.toggleLesson(line)
        await review.begin(line, marks: store) {
            XCTFail("Invalid audio must be rejected before lookup")
            return (word, "today")
        }.value
        XCTAssertNil(review.candidate)
        XCTAssertNotNil(store.notice)
        store.enqueue(word, for: line)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertNil(store.items.first?.word)
        XCTAssertTrue(store.readyIDs.isEmpty)
        store.enqueue(word, for: subtitle(delay: -3))
        XCTAssertEqual(store.readyCount, 1)
    }

    @MainActor func testTimingRepairRequiresConfirmationAndPreservesUncertainEntries() async throws {
        let root = try makeRoot(), folder = root.appendingPathComponent("StudyMarks")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let word = today, heldWord = school
        let invalid = subtitle(delay: -5), fixed = subtitle(delay: -3)
        let old = StudyMark(id: UUID(), subtitle: invalid, word: word)
        let held = StudyMark(id: UUID(), subtitle: invalid, word: heldWord, needsReview: true)
        for mark in [old, held] {
            try JSONEncoder().encode(mark).write(to: folder.appendingPathComponent(mark.id.uuidString + ".json"))
        }
        let store = StudyMarks(root: root), review = StudyWordReview()
        XCTAssertTrue(store.selectionIDs.isEmpty)
        await store.runBatch(only: [old.id, held.id], while: { true }) { _, _ in
            XCTFail("A stale checkbox cannot export an invalid clip")
            return { MinedCard() }
        }
        await review.begin(fixed, marks: store) { (word, "today") }.value
        XCTAssertEqual(review.candidate?.repairID, old.id)
        review.cancel()
        XCTAssertTrue(StudyMarks(root: root).readyIDs.isEmpty)
        await review.begin(fixed, marks: store) { (heldWord, "school") }.value
        XCTAssertNil(review.candidate)
        store.enqueue(heldWord, for: fixed, repairID: held.id)
        store.enqueue(word, for: fixed, repairID: UUID())
        XCTAssertTrue(store.readyIDs.isEmpty)
        await review.begin(fixed, marks: store) { (word, "today") }.value
        let choice = try XCTUnwrap(review.candidate)
        store.enqueue(choice.word, for: choice.subtitle, repairID: choice.repairID)
        store.enqueue(word, for: subtitle(delay: 2), repairID: old.id)
        let saved = StudyMarks(root: root)
        XCTAssertEqual(saved.items.count, 2)
        XCTAssertEqual(saved.readyIDs, [old.id])
        XCTAssertEqual(saved.items.first { $0.id == old.id }?.subtitle.delay, -3)
        XCTAssertTrue(saved.items.contains { $0.id == held.id && $0.needsReview && $0.subtitle.delay == -5 })
    }

    @MainActor func testLateMovieDurationRevalidatesWithoutChangingSavedAudioOrTranslation() async throws {
        let root = try makeRoot(), store = StudyMarks(root: root), review = StudyWordReview()
        let track = try JSONDecoder().decode(VideoSentenceTrack.self, from: Data(#"{"index":1,"count":3,"codec":42}"#.utf8))
        let original = subtitle(delay: 100, duration: nil, audio: track), word = today
        store.enqueue(word, for: original)
        let id = try XCTUnwrap(store.readyIDs.first)
        var current = subtitle(delay: 0, duration: 60)
        current.markdown = "Changed translation"
        await review.begin(current, marks: store) { (word, "today") }.value
        XCTAssertEqual(review.candidate?.repairID, id)
        store.fillMissingDurations { $0 == "film" ? 60 : nil }
        XCTAssertTrue(StudyMarks(root: root).readyIDs.isEmpty)
        store.enqueue(word, for: current, repairID: id)
        let saved = try XCTUnwrap(StudyMarks(root: root).items.first)
        XCTAssertEqual(saved.id, id)
        XCTAssertEqual(saved.subtitle.markdown, original.markdown)
        XCTAssertEqual(saved.subtitle.audioTrack, track)
        XCTAssertEqual(saved.subtitle.delay, 0)
        XCTAssertEqual(saved.subtitle.duration, 60)
    }

    func testSavedLessonRepairsTimingOnlyForTheMatchingMovieAndTrack() throws {
        let track = try SubtitleTrack(data: Data("1\n00:00:02,000 --> 00:00:04,000\n学校\n".utf8), filename: "ja.srt")
        let other = try SubtitleTrack(data: Data("1\n00:00:02,000 --> 00:00:04,000\n駅\n".utf8), filename: "ja.srt")
        let line = subtitle()
        let invalid = StudySubtitle(movieID: line.movieID, title: line.title, fingerprint: track.fingerprint,
            cue: try XCTUnwrap(track.cues.first), markdown: line.markdown, delay: -5, duration: 100,
            audioTrack: nil, geometry: line.geometry, crop: line.crop)
        XCTAssertNil(invalid.repairingTiming(movie: "other", track: track, delay: 0, duration: 100).exportTiming)
        XCTAssertNil(invalid.repairingTiming(movie: "film", track: other, delay: 0, duration: 100).exportTiming)
        let fixed = invalid.repairingTiming(movie: "film", track: track, delay: -3, duration: 100)
        XCTAssertEqual(fixed.exportTiming?.frame, 0.5)
        XCTAssertEqual(fixed.markdown, invalid.markdown)
        XCTAssertEqual(fixed.repairingTiming(movie: "film", track: track, delay: 0, duration: 100).delay, -3)
    }

    @MainActor func testDedupeIsScopedToMovieTrackCueAndReading() throws {
        let store = StudyMarks(root: try makeRoot())
        let line = subtitle()
        store.enqueue(today, for: line)
        store.enqueue(today, for: line)
        store.enqueue(.init(expression: "今日", reading: "こんにち", matched: "今日", offset: 0), for: line)
        store.enqueue(today, for: subtitle(movie: "sequel"))
        store.enqueue(today, for: subtitle(track: "alternate"))
        store.enqueue(today, for: subtitle(ordinal: 1))
        XCTAssertEqual(store.readyCount, 5)
        XCTAssertEqual(store.marks(movieID: line.movieID, fingerprint: line.fingerprint, cueID: line.cue.id).count, 2)
    }

    @MainActor func testCorruptMarkCannotDiscardAnotherOrInventDuplicates() throws {
        let root = try makeRoot()
        let store = StudyMarks(root: root)
        store.enqueue(today, for: subtitle())
        let directory = root.appendingPathComponent("StudyMarks")
        let item = try XCTUnwrap(store.items.first)
        let misplaced = directory.appendingPathComponent("other.json")
        try JSONEncoder().encode(item).write(to: misplaced)
        let damaged = directory.appendingPathComponent("damaged.json")
        try Data("bad".utf8).write(to: damaged)
        let loaded = StudyMarks(root: root)
        XCTAssertNotNil(loaded.storageError)
        XCTAssertEqual(loaded.items.map(\.id), [item.id])
        XCTAssertTrue(loaded.remove(item))
        XCTAssertTrue(StudyMarks(root: root).items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: damaged), Data("bad".utf8))
    }

    @MainActor func testCannotSendWithoutDurableReviewFlag() async throws {
        let root = try makeRoot()
        let store = StudyMarks(root: root)
        store.enqueue(today, for: subtitle())
        let directory = root.appendingPathComponent("StudyMarks")
        let backup = root.appendingPathComponent("backup")
        try FileManager.default.moveItem(at: directory, to: backup)
        try Data().write(to: directory)
        await store.runBatch(only: store.readyIDs, while: { true }) { _, _ in
            { XCTFail("A failed save must prevent the Anki request"); return MinedCard() }
        }
        XCTAssertNotNil(store.storageError)
        XCTAssertEqual(store.readyCount, 1)
        XCTAssertFalse(store.running)
    }

    @MainActor func testPlaybackAndStopAreCheckedBeforeSending() async throws {
        let store = StudyMarks(root: try makeRoot())
        store.enqueue(today, for: subtitle())
        var paused = false
        await store.runBatch(only: store.readyIDs, while: { paused }) { _, _ in
            XCTFail("Do not prepare media during playback")
            return { MinedCard() }
        }
        paused = true
        await store.runBatch(only: store.readyIDs, while: { paused }) { _, _ in
            paused = false
            return { XCTFail("Playback resumed during preparation"); return MinedCard() }
        }
        await store.runBatch(only: store.readyIDs, while: { true }) { _, _ in
            store.stop()
            return { XCTFail("Stopped during preparation"); return MinedCard() }
        }
        XCTAssertFalse(store.running)
        XCTAssertFalse(store.stopping)
        XCTAssertEqual(store.readyCount, 1)
    }

    @MainActor func testBatchCannotReenterAndOnlySendsOriginalWords() async throws {
        let store = StudyMarks(root: try makeRoot())
        let line = subtitle()
        store.toggleLesson(line)
        store.enqueue(today, for: line)
        let later = school
        var sent = [StudyWordMatch]()
        await store.runBatch(only: store.readyIDs, while: { true }) { item, word in
            XCTAssertTrue(store.running)
            XCTAssertFalse(store.remove(item))
            store.enqueue(later, for: line)
            await store.runBatch(only: store.readyIDs, while: { true }) { _, _ in
                XCTFail("Reentered during preparation")
                return { MinedCard() }
            }
            return { sent.append(word); return MinedCard(status: .added) }
        }
        XCTAssertEqual(sent, [today])
        XCTAssertEqual(store.items.compactMap(\.word), [school])
        XCTAssertEqual(store.items.filter { $0.word == nil }.count, 1)
    }

    @MainActor func testNewWordWhenTranslationFinishesDuringLookup() throws {
        let root = try makeRoot()
        let store = StudyMarks(root: root)
        var line = subtitle()
        line.markdown = nil
        store.toggleLesson(line)
        store.fillTranslations(movieID: line.movieID, fingerprint: line.fingerprint, lines: [line.cue.id:"Complete"])
        store.enqueue(today, for: line)
        let ready = StudyMarks(root: root)
        XCTAssertEqual(ready.items.first(where: { $0.word == nil })?.subtitle.markdown, "Complete")
        XCTAssertEqual(ready.items.first(where: { $0.word != nil })?.subtitle.markdown, "Complete")
    }

    @MainActor func testTranslationDuringFailedSend() async throws {
        let root = try makeRoot()
        let store = StudyMarks(root: root)
        var line = subtitle()
        line.markdown = nil
        store.enqueue(today, for: line)
        await store.runBatch(only: store.readyIDs, while: { true }) { item, _ in
            return {
                store.fillTranslations(movieID: item.subtitle.movieID, fingerprint: item.subtitle.fingerprint,
                                       lines: [item.subtitle.cue.id: "Complete"])
                return MinedCard()
            }
        }
        let restored = StudyMarks(root: root)
        XCTAssertEqual(restored.readyCount, 1)
        XCTAssertEqual(restored.items.first?.subtitle.markdown, "Complete")
    }

    @MainActor func testTranslationsArrivingDuringPreparationSurviveRetry() async throws {
        let root = try makeRoot()
        let store = StudyMarks(root: root)
        var line = subtitle()
        line.markdown = nil
        store.enqueue(today, for: line)
        store.enqueue(school, for: line)
        let first = today
        await store.runBatch(only: store.readyIDs, while: { true }) { item, word in
            if word == first {
                store.fillTranslations(movieID: line.movieID, fingerprint: line.fingerprint,
                                       lines: [line.cue.id: "Late lesson"])
            } else {
                XCTAssertEqual(item.subtitle.markdown, "Late lesson")
            }
            return { MinedCard() }
        }
        let reloaded = StudyMarks(root: root)
        XCTAssertEqual(reloaded.readyCount, 2)
        XCTAssertEqual(reloaded.items.compactMap { $0.subtitle.markdown }, ["Late lesson", "Late lesson"])
    }

    @MainActor func testPartialBatchRetriesOnlyDefiniteFailures() async throws {
        let root = try makeRoot()
        let store = StudyMarks(root: root)
        for n in 0..<3 { store.enqueue(today, for: subtitle(ordinal: n)) }
        let first = subtitle().cue.id, second = subtitle(ordinal: 1).cue.id
        await store.runBatch(only: store.readyIDs, while: { true }) { mark, _ in
            if mark.subtitle.cue.id == first { throw CocoaError(.fileNoSuchFile) }
            if mark.subtitle.cue.id == second { return { MinedCard(pictureFailed: true) } }
            return { MinedCard(status: .added) }
        }
        XCTAssertEqual(store.readyCount, 2)
        XCTAssertEqual(store.problems.count, 2)
        let reloaded = StudyMarks(root: root)
        var resent = Set<String>()
        await reloaded.runBatch(only: reloaded.readyIDs, while: { true }) { item, _ in
            return { resent.insert(item.subtitle.cue.id); return MinedCard(status: .added) }
        }
        XCTAssertEqual(resent, [first, second])
        XCTAssertTrue(StudyMarks(root: root).items.isEmpty)
    }

    #if SEIUN_MAC_BUILD
    @MainActor func testPinnedStudyLineSurvivesReopeningAndRefreshesTranslationsAndDelay() throws {
        let srt = """
        1
        00:00:02,000 --> 00:00:04,000
        昨日

        2
        00:00:05,000 --> 00:00:08,000
        今日
        """
        let track = try SubtitleTrack(data: Data(srt.utf8), filename: "ja.srt")
        let page = try XCTUnwrap(VideoTranslationPage(movieID: "film", track: track, visible: track.active(at: 6),
            translations: [:], pausedAt: 6))
        let pin = try XCTUnwrap(StudyWindowPin(page: page, index: 0))
        XCTAssertTrue(pin.keep(movieID: "film", fingerprint: nil, isOpening: true))
        let reloaded = try SubtitleTrack(data: Data(srt.utf8), filename: "ja.srt")
        XCTAssertTrue(pin.keep(movieID: "film", fingerprint: reloaded.fingerprint, isOpening: false))
        let restored = pin.page.refreshing(translations: [track.cues[0].id: "Yesterday"], delay: 0.5)
        let current = restored.currentLine(at: try XCTUnwrap(pin.selection(on: restored)))
        XCTAssertEqual(current.cue, track.cues[0])
        XCTAssertEqual(current.markdown, "Yesterday")
        XCTAssertEqual(restored.videoTime(for: current.cue), 2.5)
        XCTAssertEqual(restored.currentLine(at: restored.openingIndex).cue, track.cues[1])
    }

    @MainActor func testPinnedStudyLineCannotMoveToAnotherMovieTrackOrSnapshot() throws {
        let track = try SubtitleTrack(data: Data("1\n00:00:01,000 --> 00:00:04,000\n学校\n".utf8), filename: "ja.srt")
        func snapshot() throws -> VideoTranslationPage {
            try XCTUnwrap(VideoTranslationPage(movieID: "film", track: track, visible: track.active(at: 2),
                translations: [:], pausedAt: 2))
        }
        let page = try snapshot()
        let pin = try XCTUnwrap(StudyWindowPin(page: page, index: page.openingIndex))
        XCTAssertEqual(pin.selection(on: page), page.openingIndex)
        XCTAssertNil(pin.selection(on: try snapshot()))
        XCTAssertFalse(pin.keep(movieID: nil, fingerprint: nil, isOpening: true))
        XCTAssertFalse(pin.keep(movieID: "film", fingerprint: nil, isOpening: false))
        XCTAssertFalse(pin.keep(movieID: "other", fingerprint: track.fingerprint, isOpening: false))
        XCTAssertFalse(pin.keep(movieID: "film", fingerprint: "other", isOpening: true))
        XCTAssertNil(StudyWindowPin(page: page, index: -1))
        XCTAssertNil(StudyWindowPin(page: page, index: page.openingIndex + 1))
    }

    #endif

    @MainActor func testUnconfirmedCardIsHeldAcrossRelaunchUntilExplicitRetry() async throws {
        let root = try makeRoot()
        let store = StudyMarks(root: root)
        store.enqueue(today, for: subtitle())
        await store.runBatch(only: store.readyIDs, while: { true }) { _, _ in
            XCTAssertEqual(StudyMarks(root: root).readyCount, 1)
            return {
                XCTAssertTrue(StudyMarks(root: root).items.first?.needsReview == true)
                return MinedCard(status: .unconfirmed, studySubmissionUncertain: true)
            }
        }
        let loaded = StudyMarks(root: root)
        let held = try XCTUnwrap(loaded.items.first)
        XCTAssertTrue(held.needsReview)
        XCTAssertEqual(loaded.readyCount, 0)
        await loaded.runBatch(only: loaded.readyIDs, while: { true }) { _, _ in
            XCTFail("Anki may already have stored the card")
            return { MinedCard() }
        }
        loaded.allowRetry(held)
        let retry = StudyMarks(root: root)
        XCTAssertEqual(retry.readyCount, 1)
        await retry.runBatch(only: retry.readyIDs, while: { true }) { _, _ in { MinedCard(status: .added) } }
        XCTAssertTrue(StudyMarks(root: root).items.isEmpty)
    }
}
