import XCTest
@testable import ViewerCore

final class ImportAndSyncTests: XCTestCase {
    private func file(_ name: String) -> URL { URL(fileURLWithPath: "/examples/" + name) }

    func testSyncedJapaneseWinsRegardlessOfSelectionOrder() {
        let synced = file("Episode 006.ja-SYNCED.srt")
        let files = [file("Episode 006.en.srt"), file("Episode 006.ja.srt"), synced, file("Episode 006.srt")]
        for offset in files.indices {
            let reordered = Array(files[offset...]) + Array(files[..<offset])
            XCTAssertEqual(SubtitleSelection.best(for: "Episode 006", files: reordered), synced)
            XCTAssertEqual(SubtitleSelection.assignments(movieStems: ["Episode 006"], files: reordered), ["Episode 006": synced])
        }
    }

    func testEpisodePrefixDoesNotCaptureAnotherEpisode() {
        let files = [file("Episode 10.ja-SYNCED.srt"), file("Episode 1.ja.srt"), file("Episode 100.ja.srt")]
        XCTAssertEqual(SubtitleSelection.best(for: "Episode 1", files: files), file("Episode 1.ja.srt"))
        XCTAssertFalse(SubtitleSelection.matches(file("Episode 11.srt"), movieStem: "Episode 1"))
        XCTAssertFalse(SubtitleSelection.matches(file("Episode 1.srt.backup"), movieStem: "Episode 1"))
        XCTAssertTrue(SubtitleSelection.matches(file("EPISODE 1.JA.SRT"), movieStem: "Episode 1"))
    }

    func testStandaloneSubtitlesAreAssignedOnceToMostSpecificMovieTitle() {
        let regular = file("Episode 1.ja.srt"), special = file("Episode 1 - Special.ja-SYNCED.srt")
        let assignments = SubtitleSelection.assignments(movieStems: ["Episode 1", "Episode 1 - Special"], files: [special, regular])
        XCTAssertEqual(assignments, ["Episode 1": regular, "Episode 1 - Special": special])
        XCTAssertNil(SubtitleSelection.best(for: "Other movie", files: [regular, special]))
    }

    func testDecomposedFileNamesStillMatch() {
        let subtitle = file("か\u{3099}くえん 01.ja.srt"), translation = file("がくえん 01.translated.srt")
        XCTAssertEqual(SubtitleSelection.best(for: "がくえん 01", files: [subtitle, translation]), subtitle)
        XCTAssertEqual(SubtitleSelection.translationSidecar(for: "か\u{3099}くえん 01", files: [subtitle, translation]), translation)
    }

    func testChangeTriggeredSyncsAreSpacedWhileLifecycleSyncsStartAtOnce() {
        var queue = SyncRequestQueue()
        XCTAssertEqual(queue.changeDelay(now: 1000), 12) // nothing has synced yet: plain debounce
        XCTAssertTrue(queue.begin(at: 1000))
        XCTAssertFalse(queue.finish(needsAnotherPass: false))
        XCTAssertEqual(queue.changeDelay(now: 1010), 290) // counters and progress keep changing
        XCTAssertEqual(queue.changeDelay(now: 1295), 12) // never below the debounce
        XCTAssertEqual(queue.changeDelay(now: 2000), 12)
        // A lifecycle sync (background, foreground, player closed, Sync now) is never delayed
        // by the spacing; it does restart it.
        XCTAssertTrue(queue.begin(at: 1100))
        XCTAssertTrue(queue.finish(needsAnotherPass: true))
        XCTAssertEqual(queue.changeDelay(now: 1100), 300)
        XCTAssertEqual(queue.changeDelay(now: .nan), 12)
        XCTAssertEqual(SyncRequestQueue.changeInterval, 300)
    }

    func testDirectSyncRefusedDuringAPassFollowsUpAtOnceWhileChangesWaitOutTheSpacing() {
        var queue = SyncRequestQueue()
        XCTAssertTrue(queue.begin(at: 1000))
        // Progress and counters changed during the pass: the follow-up waits out the spacing.
        XCTAssertFalse(queue.schedule())
        XCTAssertTrue(queue.finish(needsAnotherPass: false))
        XCTAssertFalse(queue.followUpIsDirect)
        XCTAssertEqual(queue.followUpDelay(now: 1010), 290)
        // The player closed (or the app went to the background) while a pass was running: the
        // refused direct sync must run as soon as the pass ends, not five minutes later.
        XCTAssertTrue(queue.schedule()); XCTAssertTrue(queue.begin(at: 1300))
        XCTAssertFalse(queue.begin(at: 1302))
        XCTAssertTrue(queue.finish(needsAnotherPass: false))
        XCTAssertTrue(queue.followUpIsDirect)
        XCTAssertEqual(queue.followUpDelay(now: 1304), 0)
        // The follow-up pass itself clears the flag.
        XCTAssertTrue(queue.schedule()); XCTAssertTrue(queue.begin(at: 1304))
        XCTAssertFalse(queue.finish(needsAnotherPass: false))
        XCTAssertFalse(queue.followUpIsDirect)
        XCTAssertEqual(queue.followUpDelay(now: 1310), 294)
    }

    func testProgressUpdatesDoNotRestartScheduledSync() {
        var queue = SyncRequestQueue()
        XCTAssertTrue(queue.schedule())
        // Repeated change notifications while a timer is pending never create another timer.
        for _ in 0..<12 { XCTAssertFalse(queue.schedule()) }
        XCTAssertTrue(queue.isScheduled)
        XCTAssertTrue(queue.begin())
        XCTAssertFalse(queue.isScheduled)
        XCTAssertTrue(queue.isSyncing)
        XCTAssertFalse(queue.finish(needsAnotherPass: false))
    }

    func testChangesDuringUploadAndConcurrentManualSyncAreDrained() {
        var queue = SyncRequestQueue()
        XCTAssertTrue(queue.begin())
        XCTAssertFalse(queue.schedule())
        XCTAssertFalse(queue.begin())
        XCTAssertTrue(queue.isSyncing)
        XCTAssertTrue(queue.finish(needsAnotherPass: false))
        XCTAssertTrue(queue.schedule())
        XCTAssertTrue(queue.begin())
        XCTAssertFalse(queue.finish(needsAnotherPass: false))
        XCTAssertFalse(queue.isSyncing)
    }

    func testTransientFailureQueuesRetryEvenWithoutNewEdits() {
        var queue = SyncRequestQueue()
        XCTAssertTrue(queue.begin())
        XCTAssertTrue(queue.finish(needsAnotherPass: true))
        XCTAssertTrue(queue.schedule())
        XCTAssertFalse(queue.schedule())
        XCTAssertEqual(SyncRequestQueue.retryDelay(attempt: 0), 12)
        XCTAssertEqual(SyncRequestQueue.retryDelay(attempt: 1), 24)
        XCTAssertEqual(SyncRequestQueue.retryDelay(attempt: 100), 300)
        XCTAssertEqual(SyncRequestQueue.retryDelay(attempt: 0, serverDelay: 900), 900)
        XCTAssertEqual(SyncRequestQueue.retryDelay(attempt: 0, serverDelay: .nan), 12)
    }

    func testPersistenceFailureNeverAdvancesCheckpointAndReplayConverges() throws {
        enum Failure: Error { case diskFull }
        var persisted: [String: MovieState] = [:]
        var checkpoint = "old"
        var episode = MovieState(id: "episode", title: "Episode")
        episode.position = Versioned(40, date: Date(timeIntervalSince1970: 10), writer: "ipad")
        var changed = episode
        changed.delay = Versioned(1.25, date: Date(timeIntervalSince1970: 20), writer: "mac")
        let changes = [episode, changed]
        var calls = 0
        XCTAssertThrowsError(try SyncCheckpoint.commit(changes, persist: { state in
            calls += 1
            if calls == 2 { throw Failure.diskFull }
            persisted[state.id] = persisted[state.id]?.merged(with: state) ?? state
        }, advance: { checkpoint = "new" }))
        XCTAssertEqual(checkpoint, "old")
        XCTAssertEqual(persisted["episode"]?.position.value, 40)
        try SyncCheckpoint.commit(changes, persist: { state in
            persisted[state.id] = persisted[state.id]?.merged(with: state) ?? state
        }, advance: { checkpoint = "new" })
        XCTAssertEqual(checkpoint, "new")
        XCTAssertEqual(persisted["episode"], changed)
    }

    func testCheckpointWriteFailurePropagatesAfterAllRecordsPersist() {
        enum Failure: Error { case diskFull }
        var persisted: [Int] = []
        XCTAssertThrowsError(try SyncCheckpoint.commit([1, 2, 3], persist: { persisted.append($0) }, advance: { throw Failure.diskFull }))
        XCTAssertEqual(persisted, [1, 2, 3])
    }
}

final class TranslationSidecarTests: XCTestCase {
    func testTranslationRequiresTheCompleteMovieStem() {
        let exact = URL(fileURLWithPath: "/d/Movie.translated.srt")
        let sequel = URL(fileURLWithPath: "/d/Movie - 2.translated.srt")
        for files in [[exact, sequel], [sequel, exact]] {
            XCTAssertEqual(SubtitleSelection.translationSidecar(for: "Movie", files: files), exact)
            XCTAssertEqual(SubtitleSelection.translationSidecar(for: "Movie - 2", files: files), sequel)
        }
        XCTAssertNil(SubtitleSelection.translationSidecar(for: "Movie", files: [sequel]))
        for separator in [".", "-", "_", " ", " - "] {
            let file = URL(fileURLWithPath: "/d/MOVIE\(separator)TRANSLATED.SRT")
            XCTAssertEqual(SubtitleSelection.translationSidecar(for: "Movie", files: [file]), file)
        }
    }

    func testSidecarIsNeverAJapaneseCandidateButIsFoundForItsVideo() {
        let stem = "[Anime Time] Detective Conan Remastered - 007"
        let ja = URL(fileURLWithPath: "/d/\(stem).ja-SYNCED.srt")
        let translated = URL(fileURLWithPath: "/d/\(stem).translated.srt")
        let dashed = URL(fileURLWithPath: "/d/\(stem) - translated.srt")
        let other = URL(fileURLWithPath: "/d/\(stem)8.translated.srt")
        XCTAssertTrue(SubtitleSelection.isTranslationSidecar(translated))
        XCTAssertTrue(SubtitleSelection.isTranslationSidecar(dashed))
        XCTAssertFalse(SubtitleSelection.isTranslationSidecar(ja))
        XCTAssertFalse(SubtitleSelection.isTranslationSidecar(URL(fileURLWithPath: "/d/translated.mkv")))
        XCTAssertFalse(SubtitleSelection.matches(translated, movieStem: stem), "a sidecar must not become the Japanese track")
        XCTAssertEqual(SubtitleSelection.assignments(movieStems: [stem], files: [translated, ja])[stem], ja)
        XCTAssertNil(SubtitleSelection.assignments(movieStems: [stem], files: [translated])[stem], "only a sidecar selected: no Japanese track")
        XCTAssertEqual(SubtitleSelection.translationSidecar(for: stem, files: [ja, other, translated]), translated)
        XCTAssertNil(SubtitleSelection.translationSidecar(for: stem + "8", files: [translated]))
        XCTAssertNil(SubtitleSelection.translationSidecar(for: stem, files: [ja]))
    }
}

final class SelectedCandidateTests: XCTestCase {
    func testSelectedURLsWinOverListedCopiesOfTheSamePath() {
        let selected = URL(fileURLWithPath: "/Volumes/Dropbox/ep - 007.translated.srt")
        let listedSame = URL(fileURLWithPath: "/Volumes/Dropbox/./ep - 007.translated.srt")
        let listedOther = URL(fileURLWithPath: "/Volumes/Dropbox/ep - 007.ja-SYNCED.srt")
        let merged = SubtitleSelection.candidates(selected: [selected], listed: [listedSame, listedOther])
        XCTAssertEqual(merged.count, 2)
        XCTAssertTrue(merged[0] == selected, "the selected instance must be the one kept")
        XCTAssertEqual(merged[1], listedOther)
        XCTAssertEqual(SubtitleSelection.candidates(selected: [], listed: [listedOther]), [listedOther])
        XCTAssertEqual(SubtitleSelection.candidates(selected: [selected], listed: []), [selected])
    }
}
