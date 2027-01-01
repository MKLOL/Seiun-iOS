import Foundation
import XCTest
@testable import ViewerCore

final class DiagnosticsTests: XCTestCase {
    func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DiagnosticsTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testRotationIsBoundedOrderedAndSurvivesRelaunch() throws {
        let root = try directory()
        let log = try DiagnosticLog(directory: root, maximumBytes: 1024, fileCount: 3)
        try log.start(metadata: ["platform": "test"])
        for index in 0..<100 { try log.record("playback.heartbeat", fields: ["index": .count(index)]) }
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        XCTAssertLessThanOrEqual(files.count, 3)
        for file in files { XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 1024) }
        let indexes = try log.events().compactMap { $0.fields["index"].flatMap(Int.init) }
        XCTAssertEqual(indexes.last, 99); XCTAssertEqual(indexes, indexes.sorted())
        XCTAssertGreaterThan(indexes.first ?? 0, 0)
        let reopened = try DiagnosticLog(directory: root, maximumBytes: 1024, fileCount: 3)
        try reopened.start(metadata: ["platform": "test"])
        let events = try reopened.events()
        XCTAssertEqual(events.last?.event, "session.start")
        XCTAssertEqual(events.last?.fields["previous_event"], "playback.heartbeat")
        XCTAssertNotEqual(events.last?.session, events.dropLast().last?.session)
    }

    func testRelaunchSkipsMalformedLastRecordAndEmptyRotation() throws {
        let root = try directory()
        let log = try DiagnosticLog(directory: root)
        try log.record("surface.renderer_attached")
        var saved = try log.snapshot()
        saved.append(Data("broken\n".utf8))
        try saved.write(to: root.appendingPathComponent("events-1.jsonl"))
        try Data().write(to: root.appendingPathComponent("events-0.jsonl"))
        let next = try DiagnosticLog(directory: root)
        try next.start(metadata: [:])
        XCTAssertEqual(try next.events().last?.fields["previous_event"], "surface.renderer_attached")
    }

    func testPlaybackOnlyFiltersUnrelatedEventsAndPersistentIDsFromFirstWrite() async throws {
        let root = try directory()
        Diagnostics.start(directory: root, metadata: [:], playbackOnly: true)
        Diagnostics.record("library.load_started")
        Diagnostics.record("study.lookup_pressed")
        Diagnostics.record("playback.heartbeat", ["session": .id("ephemeral"), "movie": .id("stable"),
                                                   "decoded_frames": .count(125), "played_audio": .count(512)])
        Diagnostics.record("surface.layout", ["width": .number(640)])
        Diagnostics.record("player.uikit_did_disappear")
        let data = try await Diagnostics.report()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try data.split(separator: 10).map { try decoder.decode(DiagnosticEvent.self, from: $0) }
        XCTAssertEqual(events.map(\.event), ["session.start", "playback.heartbeat", "surface.layout",
                                              "player.uikit_did_disappear", "diagnostics.export"])
        let fields = try XCTUnwrap(events.first(where: { $0.event == "playback.heartbeat" })?.fields)
        XCTAssertNil(fields["movie"])
        XCTAssertEqual(fields["session"]?.count, 16)
        XCTAssertEqual(fields["decoded_frames"], "125")
        XCTAssertEqual(fields["played_audio"], "512")
    }

    func testPartialTailRepairAndTypedPrivacy() throws {
        let root = try directory()
        let log = try DiagnosticLog(directory: root)
        let secret = "sk-secret /private/My Movie.mkv Japanese subtitle"
        try log.record("import.started", fields: ["movie": .id(secret), "count": .count(2), "time": .number(.nan)])
        let file = root.appendingPathComponent("events-0.jsonl")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd(); try handle.write(contentsOf: Data("{\"partial".utf8)); try handle.close()
        let reopened = try DiagnosticLog(directory: root)
        try reopened.record("app.active")
        let data = try reopened.snapshot(), text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains(secret)); XCTAssertFalse(text.contains("partial"))
        let events = try reopened.events()
        XCTAssertEqual(events.map(\.event), ["import.started", "app.active"])
        XCTAssertEqual(events.first?.fields["movie"]?.count, 16)
        XCTAssertEqual(events.first?.fields["time"], "nonfinite")
    }

    func testAsyncExportFlushesQueuedErrorsWithoutLeakingDescriptions() async throws {
        let root = try directory()
        Diagnostics.start(directory: root, metadata: ["platform": "test"])
        let secret = "sk-sensitive /Users/me/episode.mkv"
        Diagnostics.record("study.translate_pressed", ["movie": .id(secret)])
        Diagnostics.failure("import.failed", NSError(domain: secret, code: 42, userInfo: [NSLocalizedDescriptionKey: secret,
            NSUnderlyingErrorKey: NSError(domain: NSCocoaErrorDomain, code: 513)]))
        let report = try await Diagnostics.report()
        let text = String(decoding: report, as: UTF8.self)
        XCTAssertFalse(text.contains(secret)); XCTAssertFalse(text.contains("/Users/"))
        XCTAssertTrue(text.contains("study.translate_pressed"))
        XCTAssertTrue(text.contains("513"))
        XCTAssertTrue(text.contains("diagnostics.export"))
        // A write failure leaves readable history exportable, with an explicit gap warning.
        let current = root.appendingPathComponent("events-0.jsonl")
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: current.path)
        Diagnostics.record("app.background")
        Diagnostics.flush()
        let status = await Diagnostics.status()
        XCTAssertTrue(status.contains("could not save"))
        let retained = String(decoding: try await Diagnostics.report(), as: UTF8.self)
        XCTAssertTrue(retained.contains("diagnostics.incomplete_history"))
        XCTAssertTrue(retained.contains("import.failed"))
        do { try await Diagnostics.markProblem(); XCTFail("An unsaved marker must report failure") } catch { }
        // The same evidence must also be recoverable after restarting with storage still unwritable.
        Diagnostics.start(directory: root, metadata: ["platform": "test-relaunch"])
        let afterRestart = String(decoding: try await Diagnostics.report(), as: UTF8.self)
        XCTAssertTrue(afterRestart.contains("diagnostics.incomplete_history"))
        XCTAssertTrue(afterRestart.contains("import.failed"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: current.path)
        try await Diagnostics.markProblem()
        let recovered = await Diagnostics.status()
        XCTAssertTrue(recovered.contains("Logging is active"))
        let recoveredReport = String(decoding: try await Diagnostics.report(), as: UTF8.self)
        XCTAssertTrue(recoveredReport.contains("diagnostics.logging_recovered"))
    }

    func testTransientInitializationFailureRetriesOnLaterEvent() async throws {
        let root = try directory(), blocked = root.appendingPathComponent("blocked")
        try Data("file instead of directory".utf8).write(to: blocked)
        Diagnostics.start(directory: blocked, metadata: ["platform": "test"])
        let failure = await Diagnostics.status()
        XCTAssertTrue(failure.contains("could not save"))
        try FileManager.default.removeItem(at: blocked)
        try await Task.sleep(for: .milliseconds(1100))
        Diagnostics.record("app.active")
        let report = try await Diagnostics.report()
        XCTAssertTrue(String(decoding: report, as: UTF8.self).contains("app.active"))
        XCTAssertTrue(String(decoding: report, as: UTF8.self).contains("diagnostics.logging_recovered"))
    }
}
