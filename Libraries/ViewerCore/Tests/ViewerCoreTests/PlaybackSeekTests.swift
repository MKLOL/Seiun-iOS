import XCTest
@testable import ViewerCore

final class PlaybackSeekTests: XCTestCase {
    func testInvalidDecoderClockCannotBecomeProgressOrASeekAcknowledgement() {
        for invalid in [6131.711, Double.infinity, Double.nan, -1] {
            let sample = PlaybackSeek.validatedClock(invalid, duration: 1501.040)
            XCTAssertNil(sample)
            let seek = PlaybackSeek(target: 1500.5, startedAt: 0, sourceClock: 140, playbackRate: 1)
            XCTAssertEqual(seek.sample(sample ?? .nan, at: 2), .waiting)
            XCTAssertEqual(seek.sample(sample ?? .nan, at: 16), .timedOut)
        }
        XCTAssertEqual(PlaybackSeek.validatedClock(1501.040, duration: 1501.040), 1501.040)
        XCTAssertEqual(PlaybackSeek.validatedClock(0, duration: 1501.040), 0)
        XCTAssertEqual(PlaybackSeek.validatedClock(140, duration: 0), 140)
    }
    func testPlayingSeekAcceptsDelayedObservationAfterLandingWindow() {
        let forward = PlaybackSeek(target: 144, startedAt: 0, sourceClock: 140, playbackRate: 1)
        XCTAssertEqual(forward.sample(147, at: 3), .landed(147))
        let backward = PlaybackSeek(target: 100, startedAt: 0, sourceClock: 1_200, playbackRate: 1)
        XCTAssertEqual(backward.sample(103, at: 3), .landed(103))
        XCTAssertEqual(backward.sample(120, at: 3), .waiting)
        let nearby = PlaybackSeek(target: 144.665, startedAt: 0, sourceClock: 144.251, playbackRate: 1)
        XCTAssertEqual(nearby.sample(147, at: 3), .landed(147), "The source already satisfied the immediate landing tolerance")
        XCTAssertEqual(nearby.sample(155, at: 3), .waiting)
    }

    func testDelayedObservationNeverAcknowledgesTheOldClockTrajectory() {
        let forward = PlaybackSeek(target: 144, startedAt: 0, sourceClock: 140, playbackRate: 1)
        XCTAssertEqual(forward.sample(140, at: 3), .waiting)
        // At 1× an unseeked decoder could reach 143; use a farther target to stay outside
        // the existing one-second immediate landing tolerance.
        let farther = PlaybackSeek(target: 148, startedAt: 0, sourceClock: 140, playbackRate: 1)
        XCTAssertEqual(farther.sample(143, at: 3), .waiting)
        let backward = PlaybackSeek(target: 100, startedAt: 0, sourceClock: 105, playbackRate: 1)
        XCTAssertEqual(backward.sample(105, at: 5), .waiting)
        XCTAssertEqual(backward.sample(110, at: 5), .waiting)
        XCTAssertEqual(backward.sample(105, at: 15), .timedOut)
    }

    func testDelayedObservationTracksPlayAndSpeedChanges() {
        var seek = PlaybackSeek(target: 100, startedAt: 0, sourceClock: 1_200)
        XCTAssertEqual(seek.sample(103, at: 3), .waiting, "Paused seeks have no playback allowance")
        seek.includePlaybackRate(2)
        XCTAssertEqual(seek.sample(106, at: 3), .landed(106))
        seek.includePlaybackRate(1)
        seek.includePlaybackRate(.infinity)
        seek.includePlaybackRate(.nan)
        XCTAssertEqual(seek.sample(106, at: 3), .landed(106), "A later slowdown must retain the earlier advance bound")
        XCTAssertEqual(seek.sample(120, at: 3), .waiting)
    }

    func testRestoreDoesNotAcceptCachedZeroWhileDecoderSeeks() {
        let seek = PlaybackSeek(target: 1_200, startedAt: 10)
        XCTAssertEqual(seek.sample(0, at: 10), .waiting)
        XCTAssertEqual(seek.sample(0.2, at: 12), .waiting)
        XCTAssertEqual(seek.sample(1_200.02, at: 13), .landed(1_200.02))
    }

    func testShortPausedSubtitleStepsNeverRevertToThePreSeekClock() {
        for target in [9.7, 10.4] {
            var step = PlaybackSeek(target: target, startedAt: 0, sourceClock: 10)
            XCTAssertEqual(step.sample(10, at: 0.1), .landed(target))
            XCTAssertEqual(step.sample(target - 0.05, at: 0.2), .landed(target))
            step.includePlaybackRate(1)
            XCTAssertEqual(step.sample(target + 0.3, at: 0.5), .landed(target + 0.3))
        }
    }

    func testPausedSeekCanSettleWithoutClockAdvancing() {
        let seek = PlaybackSeek(target: 250, startedAt: 10)
        XCTAssertEqual(seek.sample(1_200, at: 10.1), .waiting)
        XCTAssertEqual(seek.sample(250, at: 10.3), .landed(250))
    }

    func testNewerSeekRejectsEarlierSeekCompletion() {
        let seek = PlaybackSeek(target: 400, startedAt: 20)
        XCTAssertEqual(seek.sample(300, at: 20.2), .waiting)
        XCTAssertEqual(seek.sample(400, at: 20.4), .landed(400))
    }

    func testFailedSeekTimesOutInsteadOfFreezingClockForever() {
        let seek = PlaybackSeek(target: 90, startedAt: 20)
        XCTAssertEqual(seek.sample(12, at: 34.9), .waiting)
        XCTAssertEqual(seek.sample(12, at: 35), .timedOut)
        XCTAssertEqual(seek.sample(.nan, at: 20), .waiting)
    }

    func testSeekClampsInvalidAndOutOfRangePositions() {
        XCTAssertEqual(PlaybackSeek.clamp(-20, duration: 1_500), 0)
        XCTAssertEqual(PlaybackSeek.clamp(2_000, duration: 1_500), 1_499.9)
        XCTAssertEqual(PlaybackSeek.clamp(.infinity, duration: 1_500), 0)
        XCTAssertEqual(PlaybackSeek.clamp(20, duration: .nan), 0)
        XCTAssertLessThanOrEqual(PlaybackSeek.clamp(1e12, duration: 1e15) * 1000, Double(Int32.max))
    }
}
