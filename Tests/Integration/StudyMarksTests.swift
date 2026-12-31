// SPDX-License-Identifier: GPL-3.0-or-later
#if SEIUN_MAC_BUILD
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
#endif
