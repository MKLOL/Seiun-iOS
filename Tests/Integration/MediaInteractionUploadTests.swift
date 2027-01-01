// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import ViewerCore
import XCTest
@testable import Sui_Manga

nonisolated final class MediaInteractionUploadTests: XCTestCase {
    @MainActor private func journal(_ kind: MediaStudyKind = .video, root existing: URL? = nil,
                                    clock: @escaping () -> Double = { 1 }) throws -> MediaEpisodeHistory {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = existing ?? FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            if existing == nil { try? FileManager.default.removeItem(at: root) }
        }
        let history = MediaEpisodeHistory(kind: kind, defaults: defaults, clock: clock)
        history.configure(root: root)
        return history
    }

    private func rows(_ batch: MediaInteractionBatch) throws -> [[Any]] {
        XCTAssertLessThanOrEqual(batch.data.count, 131_072)
        XCTAssertEqual(batch.id, SHA256.hash(data: batch.data).lowercaseHex)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: batch.data) as? [String: Any])
        XCTAssertEqual(object["v"] as? Int, 1)
        let rows = try XCTUnwrap(object["events"] as? [[Any]])
        XCTAssertTrue((1...1024).contains(rows.count))
        XCTAssertTrue(rows.allSatisfy { $0.count == 13 })
        return rows
    }

    @MainActor func testStartsAfterOptInAndDoesNotSendPriorClocksOrContent() async throws {
        var time = 1.0, notices = 0
        let history = try journal(clock: { time })
        history.interactionsChanged = { notices += 1 }
        history.sample(id: "secret-path", title: "secret-title", position: 5, duration: 150, rate: 1, phase: .paused)
        time += 8
        history.record(.translationView, source: "line")
        let before = try await history.nextInteractionBatch(scope: "secret-staff")
        XCTAssertNil(before)
        try await history.beginInteractionUpload(scope: "secret-staff")
        let count = notices
        time += 2
        history.record(.wordTap, cue: SubtitleCue(start: 5, end: 8, text: "secret-subtitle"),
                       source: "secret-source", value: 4)
        let page = try await history.nextInteractionBatch(scope: "secret-staff")
        let batch = try XCTUnwrap(page)
        XCTAssertEqual(notices, count, "Reading the journal must not schedule its own upload")
        let result = try rows(batch)
        XCTAssertEqual(result.count, 1)
        let row = try XCTUnwrap(result.first)
        XCTAssertEqual((row[0] as? String)?.count, 32)
        XCTAssertEqual((row[1] as? String)?.count, 32)
        XCTAssertEqual(row[3] as? String, "wordTap")
        XCTAssertEqual(row[4] as? Int, 5000)
        XCTAssertEqual(row[7] as? Int, 2000)
        XCTAssertEqual(row[8] as? Int, 2000)
        XCTAssertTrue(row[9] is NSNull)
        XCTAssertEqual(row[10] as? Int, 4)
        XCTAssertEqual(row[11] as? Int, 5000)
        XCTAssertEqual(row[12] as? Int, 8000)
        XCTAssertFalse(String(decoding: batch.data, as: UTF8.self).contains("secret"))
        history.finish()
        XCTAssertEqual(notices, count + 1)
        _ = try await history.storageBytes()
    }

    @MainActor func testLostReceiptReplaysExactlyAndStaleAcknowledgementCannotLoseNewActivity() async throws {
        let first = try journal(.podcast)
        try await first.beginInteractionUpload(scope: "A")
        first.sample(id: "podcast", title: "private", position: 2, duration: 320, rate: 1, phase: .playing)
        let firstPage = try await first.nextInteractionBatch(scope: "A")
        let unconfirmed = try XCTUnwrap(firstPage)
        first.record(.input, source: "touch")
        first.finish()
        _ = try await first.storageBytes()
        let reopened = try journal(.podcast, root: first.root)
        try await reopened.beginInteractionUpload(scope: "A")
        let retry = try await reopened.nextInteractionBatch(scope: "A")
        XCTAssertEqual(retry?.id, unconfirmed.id)
        XCTAssertEqual(retry?.data, unconfirmed.data)
        XCTAssertEqual(retry?.more, true)
        try await reopened.acknowledgeInteractionBatch(unconfirmed, scope: "A")
        let next = try await reopened.nextInteractionBatch(scope: "A")
        let last = try XCTUnwrap(next)
        XCTAssertEqual(try rows(last).compactMap { $0[3] as? String }, ["input", "close"])
        try await reopened.acknowledgeInteractionBatch(unconfirmed, scope: "A")
        try await reopened.acknowledgeInteractionBatch(last, scope: "B")
        let afterOldReceipt = try await reopened.nextInteractionBatch(scope: "A")
        XCTAssertEqual(afterOldReceipt?.id, last.id)
        try await reopened.acknowledgeInteractionBatch(last, scope: "A")
        let empty = try await reopened.nextInteractionBatch(scope: "A")
        XCTAssertNil(empty)
    }

    @MainActor func testScopeChangesAndClearNeverReuseOldCursor() async throws {
        let h = try journal()
        try await h.beginInteractionUpload(scope: "one")
        h.sample(id: "film", title: "Film", position: 1, duration: 300, rate: 1, phase: .playing)
        let previous = try await h.nextInteractionBatch(scope: "one")
        let first = try XCTUnwrap(previous)
        h.record(.wordTap)
        try await h.beginInteractionUpload(scope: "two")
        try await h.endInteractionUpload(scope: "one")
        let old = try await h.nextInteractionBatch(scope: "one")
        let fresh = try await h.nextInteractionBatch(scope: "two")
        XCTAssertNil(old)
        XCTAssertNil(fresh)
        h.record(.input, source: "key")
        let page = try await h.nextInteractionBatch(scope: "two")
        XCTAssertEqual(try rows(XCTUnwrap(page)).count, 1)
        try await h.clear()
        h.sample(id: "different", title: "Other", position: 6, duration: 150, rate: 1, phase: .playing)
        try await h.acknowledgeInteractionBatch(first, scope: "two")
        let replacement = try await h.nextInteractionBatch(scope: "two")
        XCTAssertEqual(try rows(XCTUnwrap(replacement)).compactMap { $0[3] as? String }, ["start", "playing"])
        h.enabled = false
        let disabled = try await h.nextInteractionBatch(scope: "two")
        XCTAssertNil(disabled)
        try await h.endInteractionUpload(scope: "two")
        h.enabled = true
        let revoked = try await h.nextInteractionBatch(scope: "two")
        XCTAssertNil(revoked)
    }

    @MainActor func testClearAfterOfflineRelaunchPreservesOnlyActiveScope() async throws {
        let first = try journal()
        try await first.beginInteractionUpload(scope: "staff")
        first.sample(id: "old", title: "Film", position: 8, duration: 30, rate: 1, phase: .paused)
        first.finish()
        let old = try await first.nextInteractionBatch(scope: "staff")
        XCTAssertNotNil(old)

        // No verification or begin call yet in the new process.
        let reopened = try journal(root: first.root)
        try await reopened.clear()
        reopened.sample(id: "new", title: "Other", position: 1, duration: 30, rate: 1, phase: .playing)
        reopened.record(.wordTap)
        reopened.finish()
        try await reopened.beginInteractionUpload(scope: "staff")
        let fresh = try await reopened.nextInteractionBatch(scope: "staff")
        XCTAssertEqual(try rows(XCTUnwrap(fresh)).compactMap { $0[3] as? String },
                       ["start", "playing", "wordTap", "close"])

        try await reopened.endInteractionUpload(scope: "staff")
        let revoked = try journal(root: first.root)
        try await revoked.clear()
        revoked.sample(id: "local", title: "Local", position: 1, duration: 30, rate: 1, phase: .playing)
        revoked.finish()
        let none = try await revoked.nextInteractionBatch(scope: "staff")
        XCTAssertNil(none)
    }

    @MainActor func testBoundedPagesDrainOnceWithoutRemovingLocalHistory() async throws {
        let h = try journal()
        try await h.beginInteractionUpload(scope: "staff")
        h.sample(id: "film", title: "Film", position: 1, duration: 200, rate: 1, phase: .paused)
        for n in 0..<2400 { h.record(.wordTap, source: "subtitle", value: Double(n)) }
        h.finish()
        var values: [Int] = [], pages = 0
        while let batch = try await h.nextInteractionBatch(scope: "staff") {
            pages += 1
            guard pages <= 40 else { return XCTFail("The cursor is not moving") }
            values += try rows(batch).filter { $0[3] as? String == "wordTap" }.compactMap { $0[10] as? Int }
            try await h.acknowledgeInteractionBatch(batch, scope: "staff")
            if !batch.more { break }
        }
        XCTAssertGreaterThan(pages, 2)
        XCTAssertEqual(values, Array(0..<2400))
        let empty = try await h.nextInteractionBatch(scope: "staff")
        XCTAssertNil(empty)
        let local = try await h.summaries()
        XCTAssertEqual(local.first?.metrics.wordTaps, 2400)
    }
}
