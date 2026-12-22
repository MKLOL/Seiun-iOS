import XCTest
@testable import ViewerCore

final class VideoProgressTests: XCTestCase {
    func testPortableMillisecondsPreserveOriginalTimestampAndOnlyChangePlaybackFields() throws {
        let bytes = Data(#"{"positionMs":783599,"durationMs":1470143,"updatedAtMs":1794096417000}"#.utf8)
        let point = try JSONDecoder().decode(VideoProgress.self, from: bytes)
        let date = Date(timeIntervalSince1970: 1_794_096_417)
        XCTAssertTrue(point.valid(at: date))
        var state = MovieState(id: "movie", title: "Test")
        state.delay = Versioned(-1, date: date, writer: "local")
        let delay = state.delay
        XCTAssertNil(VideoProgress.saved(state))
        point.apply(to: &state)
        XCTAssertEqual(VideoProgress.resumeTime(state), 783.599)
        XCTAssertEqual(state.duration.value, 1470.143)
        XCTAssertEqual(state.position.date, date)
        XCTAssertEqual(state.delay, delay)
        XCTAssertEqual(VideoProgress.saved(state), point)
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(point)) as? [String: Int64])
        XCTAssertEqual(Set(keys.keys), ["positionMs", "durationMs", "updatedAtMs"])
    }

    func testMostRecentRewindWinsAndEqualTimestampsConverge() {
        let old = VideoProgress(positionMs: 9_000, durationMs: 10_000, updatedAtMs: 123)
        let rewind = VideoProgress(positionMs: 0, durationMs: 10_000, updatedAtMs: 124)
        let earlier = VideoProgress(positionMs: 8_999, durationMs: 10_000, updatedAtMs: 123)
        let shorter = VideoProgress(positionMs: 9_000, durationMs: 9_999, updatedAtMs: 123)
        XCTAssertEqual([rewind, old, earlier, shorter].sorted(), [earlier, shorter, old, rewind])
        var state = MovieState(id: "movie", title: "Test")
        old.apply(to: &state)
        XCTAssertEqual(VideoProgress.resumeTime(state), 0)
        earlier.apply(to: &state)
        XCTAssertEqual(VideoProgress.resumeTime(state), 8.999)
    }

    func testRejectInvalidAndOversizedRecordsAndUnknownWriters() {
        let date = Date(timeIntervalSince1970: 1)
        for invalid in [
            VideoProgress(positionMs: -1, durationMs: 0, updatedAtMs: 1),
            VideoProgress(positionMs: 0, durationMs: -1, updatedAtMs: 1),
            VideoProgress(positionMs: 11, durationMs: 10, updatedAtMs: 1),
            VideoProgress(positionMs: 2_147_483_648, durationMs: 0, updatedAtMs: 1),
            VideoProgress(positionMs: 0, durationMs: 2_147_483_648, updatedAtMs: 1),
            VideoProgress(positionMs: 0, durationMs: 0, updatedAtMs: 0),
            VideoProgress(positionMs: 0, durationMs: 0, updatedAtMs: 86_401_001)
        ] { XCTAssertFalse(invalid.valid(at: date)) }
        XCTAssertTrue(VideoProgress(positionMs: 100, durationMs: 0, updatedAtMs: 86_401_000).valid(at: date))
        let id = String(repeating: "a", count: 64), writer = String(repeating: "b", count: 32)
        let prefix = "sync/maps/video-progress/v1/"
        let key = prefix + id + "/" + writer + ".json"
        XCTAssertEqual(VideoProgress.movieID(key), id)
        for invalid in [key.uppercased(), key + "x", prefix + id + "//" + writer + ".json",
                        prefix + id + "/0000.json", prefix + id + "/" + writer.uppercased() + ".json"] {
            XCTAssertNil(VideoProgress.movieID(invalid))
        }
    }
}
