import AVFoundation
import os
import XCTest
@testable import Sui_Manga

nonisolated final class PodcastParityTests: XCTestCase {
    private let id = String(repeating: "a", count: 64)
    private let account = String(repeating: "b", count: 64)
    private func episode(duration: Int = 0, status: String = "ready") -> PodcastEpisode {
        PodcastEpisode(id: id, title: "Fixture", publishedAt: "2026-09-24", durationSeconds: duration, status: status, show: "show")
    }
    func testOlderCatalogueWithoutShowsOrLengthsDecodes() throws {
        let data = Data("{\"episodes\":[{\"id\":\"\(id)\",\"title\":\"Fixture\",\"published_at\":\"2026-09-24\",\"status\":\"ready\"}]}".utf8)
        let value = try PodcastRules.decoder().decode(PodcastCatalogue.self, from: data)
        XCTAssertTrue(value.shows.isEmpty)
        XCTAssertEqual(value.episodes.first?.durationSeconds, 0)
        XCTAssertTrue(value.episodes.first!.retryable)
    }
    func testLengthBoundariesAndUnknownLengths() {
        XCTAssertTrue(PodcastLength.short.includes(episode(duration: 600)))
        XCTAssertFalse(PodcastLength.short.includes(episode(duration: 601)))
        XCTAssertTrue(PodcastLength.medium.includes(episode(duration: 1200)))
        XCTAssertTrue(PodcastLength.long.includes(episode(duration: 7200)))
        XCTAssertFalse(PodcastLength.long.includes(episode(duration: 0)))
        XCTAssertTrue(PodcastLength.all.includes(episode(duration: 0)))
    }
    func testGenerationExpiresUsingBothServerAgeAndReceiptAge() {
        let generation = PodcastGeneration(episode: id, stage: "speech", done: 2, total: 4, percent: 50, ageSeconds: 20)
        XCTAssertEqual(generation.progress(for: id, worker: nil, elapsed: 69), 0.5)
        XCTAssertNil(generation.progress(for: id, worker: nil, elapsed: 70))
        XCTAssertNil(generation.progress(for: id, worker: PodcastWorker(alive: false), elapsed: 0))
        XCTAssertNil(generation.progress(for: "other", worker: nil, elapsed: 0))
    }
    func testServerRetryabilityAndTextSanitizing() {
        var episode = episode(status: "failed")
        XCTAssertFalse(episode.needsAdministrator(maxFailures: nil))
        episode.retryable = false
        XCTAssertTrue(episode.needsAdministrator(maxFailures: nil))
        XCTAssertEqual(PodcastRules.display("  one\u{202e}\n\u{3000}two  "), "one two")
        XCTAssertEqual(PodcastRules.display(String(repeating: "x", count: 1000))?.count, 300)
    }
    func testPartialProgressFromOlderServerDoesNotRejectCatalogue() throws {
        let value = try PodcastRules.decoder().decode(PodcastCatalogue.self, from: Data("{\"episodes\":[],\"generating\":{}}".utf8))
        XCTAssertNil(value.generating?.progress(for: id, worker: nil, elapsed: 0))
    }
    func testLocalFailuresNeverDisplayFilesystemPaths() {
        let error = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError, userInfo: [NSFilePathErrorKey: "/private/user/secret/lesson.mp3"])
        XCTAssertEqual(PodcastRules.failureMessage(error), "Could not save the lesson. Check the available storage and try again.")
        XCTAssertEqual(PodcastRules.failureMessage(PodcastHTTPError(status: 503, message: "Worker unavailable")), "Worker unavailable")
    }
    func testCancelledTransfersCannotReplaceRestartedSameAccountTransfer() {
        var epochs = PodcastDownloadEpochs()
        epochs.record(1)
        epochs.retire(accounts: [account])
        epochs.record(2)
        XCTAssertFalse(epochs.accepts(1, account: account, currentTaskID: 2))
        XCTAssertTrue(epochs.accepts(2, account: account, currentTaskID: 2))
        XCTAssertFalse(epochs.isRetired(2, account: account))
        XCTAssertTrue(epochs.isRetired(99, account: account), "An old transfer not yet restored is also cancelled.")
        XCTAssertFalse(epochs.accepts(2, account: account, currentTaskID: nil), "A duplicate completion cannot revive a finished transfer.")
        XCTAssertTrue(PodcastDownloadEpochs().accepts(99, account: account, currentTaskID: nil), "Cold-launch queued completions remain eligible.")
    }
    @MainActor func testColdBackgroundStartupRestoresOnlyTheValidatedCurrentAccount() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = PodcastFiles(root: root)
        let config = HttpSyncConfig(baseURL: "https://fixture.test", token: "fixture")
        let current = PodcastRules.account(baseURL: config.baseURL, token: config.token)
        files.validatedAccount = current
        _ = try files.save(PodcastCatalogue(episodes: [episode()]), account: current)
        let restored = PodcastStore(files: files, configuration: { config })
        XCTAssertTrue(restored.enabled, "Background delegate delivery cannot depend on a SwiftUI scene task.")
        XCTAssertEqual(restored.account, current)
        XCTAssertEqual(restored.catalogue.episodes.map(\.id), [id])
        let edited = PodcastStore(files: files, configuration: { HttpSyncConfig(baseURL: config.baseURL, token: "edited") })
        XCTAssertFalse(edited.enabled)
        XCTAssertTrue(edited.catalogue.episodes.isEmpty)
        XCTAssertEqual(files.validatedAccount, current, "An unvalidated edit must not remove the old account's marker or files.")
    }
    @MainActor func testCatalogueFromBeforeReconnectingTheSameTokenIsIgnored() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = PodcastFiles(root: root)
        var config = HttpSyncConfig(baseURL: "https://fixture.test", token: "fixture")
        files.validatedAccount = config.account
        let api = SuspendedPodcastAPI()
        let store = PodcastStore(files: files, api: api, configuration: { config })
        store.setVisible(true)
        let refresh = Task { await store.refresh() }
        await api.waitUntilRequested()
        config = HttpSyncConfig(baseURL: config.baseURL, token: config.token, generation: 2)
        await api.complete(PodcastCatalogue(episodes: [episode()]))
        await refresh.value
        XCTAssertTrue(store.catalogue.episodes.isEmpty)
        XCTAssertTrue(files.load(config.account).episodes.isEmpty)
        XCTAssertFalse(store.loading)
    }

    @MainActor func testHiddenScreenRejectsLateCatalogueTelemetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = PodcastFiles(root: root)
        let config = HttpSyncConfig(baseURL: "https://fixture.test", token: "fixture")
        files.validatedAccount = PodcastRules.account(baseURL: config.baseURL, token: config.token)
        let api = SuspendedPodcastAPI()
        let store = PodcastStore(files: files, api: api, configuration: { config })
        store.setVisible(true)
        let refresh = Task { await store.refresh() }
        await api.waitUntilRequested()
        store.setVisible(false)
        await api.complete(PodcastCatalogue(episodes: [episode()], worker: PodcastWorker(alive: true), generating: PodcastGeneration(episode: id, stage: "speech", done: 1, total: 2, percent: 50)))
        await refresh.value
        XCTAssertNil(store.catalogue.worker)
        XCTAssertNil(store.catalogue.generating)
        XCTAssertNil(store.receivedUptime)
        XCTAssertFalse(store.loading)
    }
    @MainActor func testLongFormAudioHandoffPreservesNewOwner() {
        let coordinator = LongFormAudioCoordinator()
        let first = UUID(), second = UUID()
        var firstPaused = false
        coordinator.begin(owner: first) { firstPaused = true; coordinator.end(owner: first) }
        coordinator.begin(owner: second) { }
        XCTAssertTrue(firstPaused)
        XCTAssertTrue(coordinator.isActive)
        XCTAssertTrue(LongFormAudioCoordinator.isAudioActive)
        coordinator.end(owner: first)
        XCTAssertTrue(coordinator.isActive)
        coordinator.end(owner: second)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertFalse(LongFormAudioCoordinator.isAudioActive)
    }
    /// Tapping a word while a podcast, audiobook or video starts must not cancel its start.
    @MainActor func testWordAudioDoesNotCancelALongFormPlayerThatIsStarting() async throws {
        let gate = DispatchSemaphore(value: 0)
        let blocked = OSAllocatedUnfairLock(initialState: false)
        // Hold the audio queue at its first request, so that the next two wait behind it together.
        let session = AudioSessionProbe { _ in
            if blocked.withLock({ first in defer { first = true }; return !first }) { gate.wait() }
        }
        defer { session.stop() }
        LongFormAudioCoordinator.activateAudio(category: .playback, mode: .spokenAudio, forLongForm: false) { _ in }
        try await wait("The first request holds the audio queue") { blocked.withLock { $0 } }

        let podcast = UUID()
        LongFormAudioCoordinator.shared.begin(owner: podcast) {}
        defer {
            LongFormAudioCoordinator.shared.end(owner: podcast)
            LongFormAudioCoordinator.deactivateAudioIfInactive()
        }
        var started = false
        LongFormAudioCoordinator.activateAudio(category: .playback, mode: .spokenAudio) { error in
            XCTAssertNil(error)
            started = true
        }
        let word = expectation(description: "The word plays too")
        LongFormAudioCoordinator.activateAudio(category: .playback, mode: .spokenAudio, options: .mixWithOthers, forLongForm: false) { _ in word.fulfill() }
        gate.signal()
        await fulfillment(of: [word], timeout: 10)
        XCTAssertTrue(started, "The podcast shows as playing and must not stay silent.")
        XCTAssertFalse(AVAudioSession.sharedInstance().categoryOptions.contains(.mixWithOthers), "The podcast keeps its own session.")
    }

    /// Stopping, or another player taking over, still cancels a start that is waiting.
    @MainActor func testAPlayerThatWasStoppedDoesNotStartLate() async throws { try await cancelWaitingStart(replaced: false) }
    @MainActor func testAPlayerThatWasReplacedDoesNotStartLate() async throws { try await cancelWaitingStart(replaced: true) }
    @MainActor private func cancelWaitingStart(replaced: Bool) async throws {
        let gate = DispatchSemaphore(value: 0)
        let blocked = OSAllocatedUnfairLock(initialState: false)
        let session = AudioSessionProbe { _ in
            if blocked.withLock({ first in defer { first = true }; return !first }) { gate.wait() }
        }
        defer { session.stop() }
        LongFormAudioCoordinator.activateAudio(category: .playback, mode: .spokenAudio, forLongForm: false) { _ in }
        try await wait("The first request holds the audio queue") { blocked.withLock { $0 } }

        let podcast = UUID(), video = UUID()
        var started: [String] = []
        LongFormAudioCoordinator.shared.begin(owner: podcast) {}
        LongFormAudioCoordinator.activateAudio(category: .playback, mode: .spokenAudio) { _ in started.append("podcast") }
        if replaced {
            // The video still opens its file, so it has not asked for the audio session yet.
            LongFormAudioCoordinator.shared.begin(owner: video) {}
        } else {
            LongFormAudioCoordinator.shared.end(owner: podcast)
        }
        let word = expectation(description: "A word asked for later plays")
        LongFormAudioCoordinator.activateAudio(category: .playback, mode: .spokenAudio, options: .mixWithOthers, forLongForm: false) { _ in word.fulfill() }
        gate.signal()
        await fulfillment(of: [word], timeout: 10)
        XCTAssertEqual(started, [])
        if replaced {
            let playing = expectation(description: "The video starts")
            LongFormAudioCoordinator.activateAudio(category: .playback, mode: .moviePlayback) { _ in started.append("video"); playing.fulfill() }
            await fulfillment(of: [playing], timeout: 10)
            XCTAssertEqual(started, ["video"])
            LongFormAudioCoordinator.shared.end(owner: video)
        }
        LongFormAudioCoordinator.deactivateAudioIfInactive()
    }

    @MainActor func testFinishedAudiobookReleasesTheAudioSessionAndPlaysAgainFromTheStart() async throws {
        let player = try audiobook(cues: [(0, 1, 0), (1, 3, 0)])
        try record(player, seconds: 3)
        let session = AudioSessionProbe()
        defer { session.stop() }

        player.togglePlayback()
        try await wait("The recording plays") { player.isPlaying && player.currentTime > 0.5 }
        XCTAssertEqual(session.activations.last, true)
        try await wait("It reaches its end") { !player.isPlaying }
        try await wait("Other apps may play again") { session.activations.last == false }
        XCTAssertGreaterThan(player.currentTime, 2.5)

        player.togglePlayback()
        try await wait("It starts over") { player.isPlaying && (0.3..<2).contains(player.currentTime) }
        try await wait("It reaches its end again") { !player.isPlaying }

        // The end is also where the book was left when it is opened again.
        let reopened = SasayakiPlayer(rootURL: player.rootURL, bridge: WebViewBridge(), loadChapter: { _, _ in }, getCurrentIndex: { 0 })
        defer { reopened.teardown() }
        reopened.restoreAudio()
        XCTAssertGreaterThan(reopened.currentTime, 2)
        try await wait("The recording is ready") { reopened.player?.currentItem?.status == .readyToPlay }
        reopened.togglePlayback()
        try await wait("One press starts it over") { reopened.isPlaying && (0.3..<2).contains(reopened.currentTime) }

        // A line chosen in the last second is played, not mistaken for the end.
        let last = SasayakiPlayer(rootURL: player.rootURL, bridge: WebViewBridge(), loadChapter: { _, _ in }, getCurrentIndex: { 0 })
        defer { last.teardown() }
        last.restoreAudio()
        try await wait("The recording is ready") { last.player?.currentItem?.status == .readyToPlay }
        last.playCue(from: SasayakiMatch(id: "last", startTime: 2.3, endTime: 3, text: "行", chapterIndex: 0, start: 1, length: 1), stop: false)
        try await wait("The line plays") { last.isPlaying }
        XCTAssertGreaterThan(last.currentTime, 2.2)
        try await wait("It ends") { !last.isPlaying }
        XCTAssertGreaterThan(last.currentTime, 2.5)
    }

    /// The position slider on the lock screen can move a paused audiobook to its end.
    @MainActor func testAudiobookMovedToItsEndWhilePausedStartsOverOnOnePress() async throws {
        let player = try audiobook(cues: [(0, 1, 0), (1, 3, 0)])
        try record(player, seconds: 3)
        player.togglePlayback()
        try await wait("The recording plays") { player.currentTime > 0.5 }
        player.togglePlayback()
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.player?.isMuted, true, "tests must not be heard")
        await player.player?.seek(to: CMTime(seconds: 3, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await wait("It stands at its end") { player.currentTime >= 2.99 }
        player.togglePlayback()
        try await wait("One press starts it over") { player.isPlaying && (0.3..<2).contains(player.currentTime) }
    }

    /// Play can be pressed before the player knows how long the recording is.
    @MainActor func testReopenedFinishedAudiobookStartsOverOnAnEarlyPress() async throws {
        let player = try audiobook(cues: [(0, 1, 0), (1, 3, 0)])
        try record(player, seconds: 3)
        player.togglePlayback()
        try await wait("The recording plays") { player.currentTime > 0.5 }
        try await wait("It reaches its end") { !player.isPlaying }
        let reopened = SasayakiPlayer(rootURL: player.rootURL, bridge: WebViewBridge(), loadChapter: { _, _ in }, getCurrentIndex: { 0 })
        defer { reopened.teardown() }
        reopened.restoreAudio()
        XCTAssertGreaterThan(reopened.currentTime, 2)
        XCTAssertNotEqual(reopened.player?.currentItem?.status, .readyToPlay)
        reopened.togglePlayback()
        try await wait("One press starts it over") { reopened.isPlaying && (0.3..<2).contains(reopened.currentTime) }
    }

    /// iOS stops the sound when headphones are removed, but tells only the app in Now Playing.
    @MainActor func testAudiobookPausesWhenHeadphonesAreRemoved() async throws {
        let player = try audiobook(cues: [(0, 1, 0), (1, 20, 0)])
        try record(player, seconds: 20)
        func routeChanged(_ reason: AVAudioSession.RouteChangeReason) {
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
                                            userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
        }
        player.togglePlayback()
        try await wait("The recording plays") { player.currentTime > 0.5 }
        routeChanged(.newDeviceAvailable)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(player.isPlaying, "Plugging headphones in changes nothing.")
        routeChanged(.oldDeviceUnavailable)
        try await wait("It pauses") { !player.isPlaying }
        XCTAssertFalse(LongFormAudioCoordinator.shared.isActive)
    }

    @MainActor func testSentenceModeExportsOnlyTheTappedChaptersAudiobookCue() async throws {
        let player = try audiobook(cues: [])
        let sentence = ReaderSentence(spine: 1, start: 4, length: 2, text: "夜空", paragraph: 0)
        let first = SasayakiMatch(id: "a", startTime: 0, endTime: 0.5, text: "星空", chapterIndex: 0, start: 4, length: 2)
        let second = SasayakiMatch(id: "b", startTime: 1, endTime: 3, text: "夜空", chapterIndex: 1, start: 4, length: 2)
        player.matchData = SasayakiMatchData(matches: [first, second], unmatched: 0)
        XCTAssertNil(SentenceReaderView.miningAudio(for: sentence, offset: 5, player: player))
        try record(player, seconds: 4)
        XCTAssertNil(SentenceReaderView.miningAudio(for: sentence, offset: 6, player: player))
        XCTAssertNil(SentenceReaderView.miningAudio(for: sentence, offset: nil, player: player))
        let export = try XCTUnwrap(SentenceReaderView.miningAudio(for: sentence, offset: 5, player: player))
        let bytes = await export()
        let file = player.rootURL.appendingPathComponent("sentence.m4a")
        try XCTUnwrap(bytes).write(to: file)
        let duration = try await AVURLAsset(url: file).load(.duration)
        XCTAssertEqual(duration.seconds, 2, accuracy: 0.1)
        player.matchData = SasayakiMatchData(matches: [first], unmatched: 0)
        let stale = await export()
        XCTAssertNil(stale)
        XCTAssertNil(SentenceReaderView.miningAudio(for: sentence, offset: 5, player: player))
    }

    @MainActor private func record(_ player: SasayakiPlayer, seconds: Int) throws {
        let recording = player.rootURL.appendingPathComponent("recording.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let frames = AVAudioFrameCount(seconds * 8000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try AVAudioFile(forWriting: recording, settings: format.settings).write(from: buffer)
        try player.importAudio(from: recording)
    }

    @MainActor private func wait(_ what: String, line: UInt = #line, until condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), what, line: line)
    }

    /// A fold, a rotation or a lost web process draws the chapter again without its highlight.
    @MainActor func testAudiobookHighlightReturnsWhenTheChapterIsDrawnAgain() throws {
        let bridge = WebViewBridge()
        let player = try audiobook(cues: [(0, 2, 0), (2, 4, 0), (4, 6, 1)], bridge: bridge)
        func sent() -> [String] {
            defer { bridge.pendingCommands = [] }
            return bridge.pendingCommands.map {
                switch $0 {
                case .highlightSasayakiCue(let id, let reveal): "\(id)\(reveal ? " revealed" : "")"
                case .clearSasayakiCue: "clear"
                default: "other"
                }
            }
        }
        player.hasPlayedOnce = true
        player.currentTime = 3
        player.prepareTransition()
        player.handleRestoreCompleted(currentIndex: 0)
        XCTAssertEqual(sent(), ["cue 1 revealed"], "A new chapter turns to its line.")
        player.handleRestoreCompleted(currentIndex: 0)
        XCTAssertEqual(sent(), ["cue 1"], "The same chapter drawn again shows the line without turning the page.")
        player.handleRestoreCompleted(currentIndex: 1)
        XCTAssertEqual(sent(), [], "Another chapter does not hold this line.")

        player.visualUpdatesSuspended = true
        player.currentTime = 1
        player.handleRestoreCompleted(currentIndex: 0)
        XCTAssertEqual(sent(), [], "Sentence mode covers the page.")
        player.visualUpdatesSuspended = false
        player.handleRestoreCompleted(currentIndex: 0)
        XCTAssertEqual(sent(), ["cue 0"], "Leaving it shows the line reached meanwhile.")
    }

    func testRequestsUseBearerHeadersAndRejectCredentialURLs() throws {
        let request = try PodcastAPI.request(config: HttpSyncConfig(baseURL: "https://example.test/api/book_sync", token: "secret"), suffix: "/access")
        XCTAssertEqual(request.url?.absoluteString, "https://example.test/api/book_sync/v1/podcasts/access")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        XCTAssertThrowsError(try PodcastAPI.request(config: HttpSyncConfig(baseURL: "https://user:password@example.test/api", token: "secret"), suffix: ""))
        XCTAssertThrowsError(try PodcastAPI.request(config: HttpSyncConfig(baseURL: "https://example.test/api?token=bad", token: "secret"), suffix: ""))
    }
    @MainActor func testDownloadedLessonsAndShowNamesSurviveArchivedFeedAndRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = PodcastFiles(root: root)
        let show = PodcastShow(id: "show", name: "Saved show")
        let old = PodcastCatalogue(episodes: [episode()], shows: [show], worker: PodcastWorker(alive: true), generating: PodcastGeneration(episode: id, stage: "speech", done: 1, total: 2, percent: 50))
        _ = try files.save(old, account: account)
        try files.remember(episode(), account: account, shows: [show])
        try Data([1, 2, 3]).write(to: files.audio(account: account, id: id)!)
        let updated = try files.save(PodcastCatalogue(), account: account)
        XCTAssertEqual(updated.episodes.map(\.id), [id])
        let restarted = PodcastFiles(root: root).load(account)
        XCTAssertEqual(restarted.shows.first?.name, "Saved show")
        XCTAssertNil(restarted.worker); XCTAssertNil(restarted.generating)
        XCTAssertEqual(restarted.episodes.count, 1)
        XCTAssertNil(files.audio(account: "../escape", id: id))
        files.validatedAccount = account
        XCTAssertEqual(files.validatedAccount, account)
        files.validatedAccount = nil
        XCTAssertTrue(files.isDownloaded(account: account, id: id))
    }
    @MainActor func testDownloadCompletingAfterArchiveKeepsMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = PodcastFiles(root: root)
        try files.remember(episode(), account: account, shows: [PodcastShow(id: "show", name: "Saved")])
        _ = try files.save(PodcastCatalogue(), account: account)
        try Data([1]).write(to: files.audio(account: account, id: id)!)
        XCTAssertEqual(files.load(account).episodes.first?.id, id)
    }

    /// An audiobook with `cues` given as start, end and chapter.
    @MainActor private func audiobook(cues: [(start: Double, end: Double, chapter: Int)], bridge: WebViewBridge = WebViewBridge()) throws -> SasayakiPlayer {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("audiobook-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let matches = cues.enumerated().map { index, cue in
            SasayakiMatch(id: "cue \(index)", startTime: cue.start, endTime: cue.end, text: "行", chapterIndex: cue.chapter, start: index, length: 1)
        }
        try BookStorage.save(SasayakiMatchData(matches: matches, unmatched: 0), inside: root, as: FileNames.sasayakiMatch)
        let player = SasayakiPlayer(rootURL: root, bridge: bridge, loadChapter: { _, _ in }, getCurrentIndex: { 0 })
        addTeardownBlock { @MainActor in
            player.teardown()
            try? FileManager.default.removeItem(at: root)
        }
        return player
    }
}

private actor SuspendedPodcastAPI: PodcastServing {
    private var requested = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var response: CheckedContinuation<PodcastCatalogue, Never>?
    func access(config: HttpSyncConfig) async throws -> Bool { true }
    func prepare(config: HttpSyncConfig, id: String) async throws -> PodcastEpisode { throw URLError(.unsupportedURL) }
    func catalogue(config: HttpSyncConfig) async throws -> PodcastCatalogue {
        requested = true
        for waiter in waiters { waiter.resume() }; waiters = []
        return await withCheckedContinuation { response = $0 }
    }
    func waitUntilRequested() async {
        if requested { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func complete(_ value: PodcastCatalogue) { response?.resume(returning: value); response = nil }
}

/// Records what the app asks of the shared audio session, and can hold a request up.
private nonisolated final class AudioSessionProbe: @unchecked Sendable {
    private typealias SetActive = @convention(c) (AVAudioSession, Selector, Bool, UInt, UnsafeMutableRawPointer?) -> Bool
    private let method: Method, original: IMP
    private let lock = NSLock()
    private var recorded: [Bool] = []
    var activations: [Bool] { lock.withLock { recorded } }

    init(before: @escaping @Sendable (Bool) -> Void = { _ in }) {
        let selector = NSSelectorFromString("setActive:withOptions:error:")
        method = class_getInstanceMethod(AVAudioSession.self, selector)!
        original = method_getImplementation(method)
        let next = unsafeBitCast(original, to: SetActive.self)
        let block: @convention(block) (AVAudioSession, Bool, UInt, UnsafeMutableRawPointer?) -> Bool = { [weak self] session, active, options, error in
            before(active)
            if let self { self.lock.withLock { self.recorded.append(active) } }
            return next(session, selector, active, options, error)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
    func stop() { method_setImplementation(method, original) }
}
