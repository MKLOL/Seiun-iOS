import XCTest
import ImageIO
import UIKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import enum ViewerCore.Diagnostics
@testable import Sui_Manga

nonisolated final class BookSyncBugReportTests: XCTestCase {
    private actor Inbox {
        private(set) var requests: [URLRequest] = []
        private(set) var stagedFiles: [URL] = []

        func record(_ stagedFile: URL) {
            stagedFiles.append(stagedFile)
        }

        func receive(_ request: URLRequest, status: Int = 201, id: String? = nil) throws -> (Data, URLResponse) {
            requests.append(request)
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return (try JSONEncoder().encode(["id": id ?? url.lastPathComponent]), response)
        }
    }

    @MainActor func testLogsArePreviewedAndFrozenForRetryAndOptOutRemovesThemEverywhere() async throws {
        let log = SupportLog()
        let now = Date()
        log.append(.videoSuspended, at: now.addingTimeInterval(-10))
        log.append(.videoStalled, at: now.addingTimeInterval(-2))
        var draft = BugReportDraft.current
        draft.logSnapshot = log.snapshot(now: now)
        draft.description = " Paused 😴 "
        XCTAssertTrue(draft.attachLogs)
        let preview = try XCTUnwrap(draft.previewLog)
        XCTAssertTrue(preview.contains("-10s  Video suspended\n-2s  Video stalled"))
        XCTAssertTrue(draft.body.hasSuffix(preview))
        let delivery = BookSyncBugDelivery()
        let inbox = Inbox()
        let config = HttpSyncConfig(baseURL: HttpSyncSettingsStore.defaultBaseURL, token: UUID().uuidString)
        await delivery.submit(BookSyncBugReport(draft: draft, attachment: nil), config: config) { request in
            try await inbox.receive(request, status: 500)
        }
        XCTAssertEqual(delivery.failure, .unconfirmed)
        log.append(.videoRecovered)
        await delivery.submit(BookSyncBugReport(draft: draft, attachment: nil), config: config) { request in
            try await inbox.receive(request, status: 200)
        }
        let sent = await inbox.requests
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.first?.url, sent.last?.url)
        for request in sent {
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
            XCTAssertEqual(json["description"], "Paused 😴\n\n" + preview)
            XCTAssertFalse(json.values.contains(config.token))
            XCTAssertFalse(json.keys.contains("logs"))
        }
        draft.attachLogs = false
        XCTAssertNil(draft.previewLog)
        XCTAssertFalse(draft.body.contains("diagnostics"))
        XCTAssertFalse(try XCTUnwrap(draft.mailURL).absoluteString.contains("diagnostics"))
        delivery.edited()
        await delivery.submit(BookSyncBugReport(draft: draft, attachment: nil), config: config) { request in
            try await inbox.receive(request)
        }
        let requests = await inbox.requests
        let clean = try XCTUnwrap(requests.last)
        XCTAssertNotEqual(clean.url, sent.last?.url)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(clean.httpBody)) as? [String: String])
        XCTAssertEqual(json["description"], "Paused 😴")
    }

    @MainActor func testLogBoundsKeepNewestCompleteEventsWithoutChangingDescriptionOrEmptyRules() throws {
        let log = SupportLog()
        let now = Date()
        log.append(.syncFailed, at: now.addingTimeInterval(-86401))
        var draft = BugReportDraft.current
        draft.logSnapshot = log.snapshot(now: now)
        XCTAssertFalse(try XCTUnwrap(draft.previewLog).contains("Sync encountered errors"))
        log.append(.videoFailed, at: now)
        for _ in 0..<SupportLog.capacity { log.append(.mangaOpened, at: now) }
        log.append(.videoRecovered, at: now)
        draft.logSnapshot = log.snapshot(now: now)
        XCTAssertFalse(try XCTUnwrap(draft.previewLog).contains("Video playback failed"))
        XCTAssertEqual(BookSyncBugReport(draft: draft, attachment: nil).validationError, .empty)
        draft.description = String(repeating: "🐾", count: 3900)
        let bounded = BookSyncBugReport(draft: draft, attachment: nil)
        XCTAssertNil(bounded.validationError)
        XCTAssertTrue(bounded.description.hasPrefix(draft.description + "\n\n"))
        XCTAssertTrue(bounded.description.hasSuffix(try XCTUnwrap(draft.previewLog)))
        XCTAssertTrue(bounded.description.contains("Video recovered"))
        XCTAssertLessThanOrEqual(bounded.description.unicodeScalars.count, 4_000)
        draft.description += String(repeating: "雪", count: 100)
        XCTAssertEqual(BookSyncBugReport(draft: draft, attachment: nil).validationError, .noLogSpace)
        draft.attachLogs = false
        let full = BookSyncBugReport(draft: draft, attachment: nil)
        XCTAssertNil(full.validationError)
        XCTAssertEqual(full.description, draft.description)
        draft.description += "!"
        XCTAssertEqual(BookSyncBugReport(draft: draft, attachment: nil).validationError, .tooLong)
    }

    @MainActor func testAccountChangeDropsPreviousEventsEvenWithAnOpenReport() throws {
        let log = SupportLog()
        log.append(.videoStalled)
        var draft = BugReportDraft.current
        draft.logSnapshot = log.snapshot()
        draft.description = "My report"
        XCTAssertTrue(try XCTUnwrap(draft.previewLog).contains("Video stalled"))
        log.resetForAccountChange()
        XCTAssertNil(draft.previewLog)
        XCTAssertFalse(draft.body.contains("Video stalled"))
        XCTAssertFalse(BookSyncBugReport(draft: draft, attachment: nil).description.contains("Video stalled"))
        draft.attachLogs = false
        log.append(.syncStarted)
        draft.refreshLogsIfNeeded(from: log)
        XCTAssertFalse(draft.attachLogs)
        XCTAssertNil(draft.previewLog)
        XCTAssertEqual(draft.description, "My report")
        draft.attachLogs = true
        let next = try XCTUnwrap(draft.previewLog)
        XCTAssertTrue(next.contains("Sync started"))
        XCTAssertFalse(next.contains("Video stalled"))
    }

    @MainActor func testScreenshotAndLogsCanTravelTogetherOrIndependently() throws {
        let bytes = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).pngData { _ in }
        let image = try BugReportImage.sanitized(bytes)
        var draft = BugReportDraft.current
        let report = BookSyncBugReport(draft: draft, attachment: image)
        XCTAssertNil(report.validationError)
        XCTAssertEqual(report.description, draft.previewLog)
        XCTAssertEqual(report.screenshotBase64, image.jpeg)
        draft.attachLogs = false
        let mediaOnly = BookSyncBugReport(draft: draft, attachment: image)
        XCTAssertNil(mediaOnly.validationError)
        XCTAssertEqual(mediaOnly.description, "")
        XCTAssertEqual(mediaOnly.screenshotBase64, image.jpeg)
    }

    func testOnlyOfficialLimitsResponseCanIncreaseVideoAllowance() async throws {
        let official = HttpSyncSettingsStore.defaultBaseURL
        let config = HttpSyncConfig(baseURL: official, token: UUID().uuidString)
        let regular = 10 * 1_048_576
        let admin = 40 * 1_048_576
        let endpoint = try XCTUnwrap(URL(string: official + "/v1/bug-reports/limits"))
        let other = try XCTUnwrap(URL(string: "https://example.org/api/book_sync"))
        let grant = try JSONEncoder().encode(["maxVideoBytes": admin])
        let cases: [(Int, URL, Data, Int)] = [
            (200, endpoint, grant, admin),
            (200, endpoint, try JSONEncoder().encode(["maxVideoBytes": regular]), regular),
            (200, endpoint, try JSONEncoder().encode(["maxVideoBytes": admin + 1]), regular),
            (200, endpoint, Data("{}".utf8), regular),
            (404, endpoint, grant, regular),
            (200, other, grant, regular)
        ]
        for (status, url, data, expected) in cases {
            let limit = await BookSyncBugReport.videoLimit(config: config) { request in
                XCTAssertEqual(request.url, endpoint)
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertNil(request.httpBody)
                XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + config.token)
                return (data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
            }
            XCTAssertEqual(limit, expected)
        }
        let offline = await BookSyncBugReport.videoLimit(config: config) { _ in throw URLError(.notConnectedToInternet) }
        XCTAssertEqual(offline, regular)
        for inactive in [HttpSyncConfig(baseURL: other.absoluteString, token: config.token),
                         HttpSyncConfig(baseURL: official, token: "")] {
            let fallback = await BookSyncBugReport.videoLimit(config: inactive) { _ in
                XCTFail("Never send credentials to an unofficial endpoint or query a signed-out account")
                throw URLError(.badURL)
            }
            XCTAssertEqual(fallback, regular)
        }
    }

    #if DEBUG
    @MainActor func testVideoOnlyPUTUsesOneMP4AndCleansStagingOnSuccessAndRetry() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: source) }
        try await VideoTestClip.write(to: source, seconds: 2, framesPerSecond: 6)
        let video = try await BugReportVideo.prepare(source, maximumBytes: BookSyncBugReport.regularVideoLimit)
        let draft = BugReportDraft(area: .video, description: " \n", version: "1.2 (123)", device: "iPad · iPadOS 26")
        let report = BookSyncBugReport(draft: draft, attachment: nil, video: video)
        let config = HttpSyncConfig(baseURL: HttpSyncSettingsStore.defaultBaseURL, token: UUID().uuidString)
        let inbox = Inbox()
        let id = "a123456789012345"
        let noJSON: BookSyncBugReport.Transport = { _ in
            XCTFail("A video must never silently become a text-only report")
            throw URLError(.badURL)
        }
        for status in [201, 200] {
            try await report.send(id: id, config: config, fileTransport: { request, url in
                await inbox.record(url)
                XCTAssertEqual(request.httpMethod, "PUT")
                XCTAssertEqual(request.url?.absoluteString, config.baseURL + "/v1/bug-reports/" + id)
                XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + config.token)
                XCTAssertNil(request.httpBody)
                XCTAssertNotEqual(url, source)
                XCTAssertNotEqual(url, video.url)
                let type = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
                let prefix = "multipart/form-data; boundary="
                XCTAssertTrue(type.hasPrefix(prefix))
                let boundary = type.dropFirst(prefix.count)
                XCTAssertFalse(boundary.isEmpty)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
                let fields = ["area": "Video", "platform": "ios", "description": "", "version": "1.2 (123)", "device": "iPad · iPadOS 26"]
                var expected = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"report\"\r\nContent-Type: application/json; charset=utf-8\r\n\r\n".utf8)
                expected.append(try encoder.encode(fields))
                expected.append(Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"video\"; filename=\"report.mp4\"\r\nContent-Type: video/mp4\r\n\r\n".utf8))
                expected.append(try Data(contentsOf: video.url))
                expected.append(Data("\r\n--\(boundary)--\r\n".utf8))
                XCTAssertTrue(try Data(contentsOf: url) == expected)
                return try await inbox.receive(request, status: status)
            }, transport: noJSON)
        }
        var withLogs = BugReportDraft.current
        withLogs.area = .video
        let preview = try XCTUnwrap(withLogs.previewLog)
        let verification = Inbox()
        for include in [true, false] {
            withLogs.attachLogs = include
            let videoReport = BookSyncBugReport(draft: withLogs, attachment: nil, video: video)
            let reportID = include ? "b123456789012345" : "c123456789012345"
            try await videoReport.send(id: reportID, config: config, fileTransport: { request, url in
                let data = try Data(contentsOf: url)
                let start = try XCTUnwrap(data.range(of: Data("\r\n\r\n".utf8))).upperBound
                let end = try XCTUnwrap(data.range(of: Data("\r\n--".utf8), in: start..<data.count)).lowerBound
                let fields = try JSONDecoder().decode([String: String].self, from: data[start..<end])
                XCTAssertEqual(fields["description"], include ? preview : "")
                return try await verification.receive(request)
            }, transport: noJSON)
        }
        let failures: [(Int, BookSyncBugReport.Failure)] = [
            (201, .unconfirmed), (400, .videoUnavailable), (404, .videoUnavailable),
            (413, .videoTooLarge), (415, .videoUnavailable), (503, .videoUnavailable), (401, .connection),
            (409, .conflict), (429, .busy), (507, .full)
        ]
        for (status, expected) in failures {
            do {
                try await report.send(id: id, config: config, fileTransport: { request, url in
                    await inbox.record(url)
                    return try await inbox.receive(request, status: status, id: "wrong-id")
                }, transport: noJSON)
                XCTFail("Accepted an invalid video receipt for status \(status)")
            } catch let error as BookSyncBugReport.Failure { XCTAssertEqual(error, expected) }
        }
        do {
            try await report.send(id: id, config: config, fileTransport: { _, url in
                await inbox.record(url)
                throw URLError(.timedOut)
            }, transport: noJSON)
            XCTFail("Confirmed an interrupted upload")
        } catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
        let staged = await inbox.stagedFiles
        XCTAssertEqual(staged.count, failures.count + 3)
        XCTAssertTrue(staged.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.url.path), "The draft must survive an interrupted upload")

        let png = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).pngData { _ in }
        let image = try BugReportImage.sanitized(png)
        XCTAssertEqual(BookSyncBugReport(draft: draft, attachment: image, video: video).validationError, .invalid)
        try Data([0]).write(to: video.url)
        do {
            try await report.send(id: id, config: config, fileTransport: { _, _ in
                XCTFail("A changed attachment must not leave the device")
                throw URLError(.badURL)
            }, transport: noJSON)
            XCTFail("Accepted a truncated attachment")
        } catch let error as BookSyncBugReport.Failure { XCTAssertEqual(error, .invalid) }
    }
    #endif

    @MainActor func testScreenshotOnlySendsVisibleFieldsAndConfirmsMatchingID() async throws {
        let draft = BugReportDraft(area: .video, description: " \n", version: "1.2 (123)", device: "iPad · iPadOS 26")
        let input = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 20)).pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 20))
        }
        let image = try BugReportImage.sanitized(input)
        let report = BookSyncBugReport(draft: draft, attachment: image)
        let config = HttpSyncConfig(baseURL: HttpSyncSettingsStore.defaultBaseURL, token: UUID().uuidString)
        let delivery = BookSyncBugDelivery()
        let inbox = Inbox()
        await delivery.submit(report, config: config) { request in
            // Simulate a second tap before the first response arrives.
            await delivery.submit(report, config: config) { try await inbox.receive($0) }
            return try await inbox.receive(request)
        }
        let id = try XCTUnwrap(delivery.receipt)
        XCTAssertNotNil(id.range(of: "^[0-9a-f]{16}$", options: .regularExpression))
        await delivery.submit(report, config: config) { try await inbox.receive($0) }
        let requests = await inbox.requests
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.absoluteString, "https://seiun.moe/api/book_sync/v1/bug-reports/" + id)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + config.token)
        let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
        XCTAssertEqual(body, ["area": "Video", "platform": "ios", "description": "", "version": draft.version,
                              "device": draft.device, "screenshotBase64": image.jpeg.base64EncodedString()])
        XCTAssertLessThanOrEqual(image.jpeg.count, 4 * 1_024 * 1_024)
    }

    @MainActor func testLostResponseRetriesSamePUTUntilEdited() async throws {
        let config = HttpSyncConfig(baseURL: HttpSyncSettingsStore.defaultBaseURL, token: UUID().uuidString)
        var draft = BugReportDraft(area: .manga, description: " 読めない ", version: "1.2", device: "iPhone")
        let report = BookSyncBugReport(draft: draft, attachment: nil)
        let inbox = Inbox()
        let delivery = BookSyncBugDelivery()
        await delivery.submit(report, config: config) {
            _ = try await inbox.receive($0)
            throw URLError(.timedOut)
        }
        XCTAssertNil(delivery.receipt)
        XCTAssertEqual(delivery.failure, .unconfirmed)
        await delivery.submit(report, config: config) { try await inbox.receive($0, status: 200) }
        let firstID = try XCTUnwrap(delivery.receipt)
        XCTAssertNil(delivery.failure)
        delivery.edited()
        XCTAssertNil(delivery.receipt)
        draft.description = "別の報告"
        await delivery.submit(BookSyncBugReport(draft: draft, attachment: nil), config: config) {
            try await inbox.receive($0)
        }
        let newID = try XCTUnwrap(delivery.receipt)
        XCTAssertNotEqual(firstID, newID)
        let requests = await inbox.requests
        XCTAssertEqual(requests.map { $0.url?.lastPathComponent }, [firstID, firstID, newID])
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.httpBody, requests.dropFirst().first?.httpBody)
        let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
        XCTAssertEqual(body["description"], "読めない")
        XCTAssertNil(body["screenshotBase64"])
    }

    @MainActor func testInvalidDraftAndUnofficialConnectionsNeverReachTransport() async {
        let official = "https://seiun.moe/api/book_sync"
        let token = UUID().uuidString
        let config = HttpSyncConfig(baseURL: official, token: token)
        let delivery = BookSyncBugDelivery()
        let inbox = Inbox()
        let transport: BookSyncBugReport.Transport = { try await inbox.receive($0) }
        var draft = BugReportDraft(description: "\n ", version: "1.2", device: "iPad")
        await delivery.submit(BookSyncBugReport(draft: draft, attachment: nil), config: config, transport: transport)
        XCTAssertEqual(delivery.failure, .empty)
        draft.description = String(repeating: "🦊", count: 4_001)
        await delivery.submit(BookSyncBugReport(draft: draft, attachment: nil), config: config, transport: transport)
        XCTAssertEqual(delivery.failure, .tooLong)
        draft.description.removeLast()
        let report = BookSyncBugReport(draft: draft, attachment: nil)
        XCTAssertNil(report.validationError)
        for base in ["https://example.com/api/book_sync", "https://dragos.games/api/book_sync", "http://seiun.moe/api/book_sync", official + "/other",
                     official + "?test", "https://seiun.moe.example.com/api/book_sync", official + "#fragment"] {
            let other = HttpSyncConfig(baseURL: base, token: token)
            await delivery.submit(report, config: other, transport: transport)
            XCTAssertEqual(delivery.failure, .connection)
        }
        for invalid in ["", " ", "x\ny"] {
            let inactive = HttpSyncConfig(baseURL: official, token: invalid)
            await delivery.submit(report, config: inactive, transport: transport)
            XCTAssertEqual(delivery.failure, .connection)
        }
        let requests = await inbox.requests
        XCTAssertTrue(requests.isEmpty)
    }

    @MainActor func testRejectsMismatchedReceiptRedirectAndHTTPFailures() async throws {
        let config = HttpSyncConfig(baseURL: HttpSyncSettingsStore.defaultBaseURL, token: UUID().uuidString)
        let draft = BugReportDraft(description: "Subtitle wraps", version: "1.2", device: "iPad")
        let report = BookSyncBugReport(draft: draft, attachment: nil)
        let inbox = Inbox()
        let delivery = BookSyncBugDelivery()
        await delivery.submit(report, config: config) { try await inbox.receive($0, id: "wrong-id") }
        XCTAssertNil(delivery.receipt)
        XCTAssertEqual(delivery.failure, .unconfirmed)
        let failures: [(Int, BookSyncBugReport.Failure)] = [
            (204, .unconfirmed), (307, .unconfirmed), (400, .invalid), (401, .connection),
            (403, .connection), (413, .tooLarge), (429, .busy), (500, .unconfirmed),
            (507, .full), (409, .conflict)
        ]
        for (code, expected) in failures {
            await delivery.submit(report, config: config) { try await inbox.receive($0, status: code) }
            XCTAssertNil(delivery.receipt)
            XCTAssertEqual(delivery.failure, expected)
        }
        let requests = await inbox.requests
        let previous = try XCTUnwrap(requests.last?.url?.lastPathComponent)
        await delivery.submit(report, config: config) { try await inbox.receive($0) }
        XCTAssertNotEqual(previous, try XCTUnwrap(delivery.receipt))
    }
}

nonisolated final class RuntimeRegressionTests: XCTestCase {
    func testBugReportRejectsUnreadableAndExcessivelyWideScreenshots() throws {
        XCTAssertThrowsError(try BugReportImage.sanitized(Data()))
        XCTAssertThrowsError(try BugReportImage.sanitized(Data("unreadable".utf8)))
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 16_385, height: 4, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        let bytes = NSMutableData()
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, try XCTUnwrap(bitmap.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        XCTAssertThrowsError(try BugReportImage.sanitized(bytes as Data))
    }

    func testBugReportOrientsAndBoundsTheAttachmentWithoutSharingPhotoMetadata() throws {
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 3_200, height: 400, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 1_600, y: 0, width: 1_600, height: 400))
        let bytes = NSMutableData()
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil))
        let metadata: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFImageDescription: "private caption"],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLatitude: 1.0,
                kCGImagePropertyGPSLongitudeRef: "E", kCGImagePropertyGPSLongitude: 2.0
            ] as [CFString: Any]
        ]
        CGImageDestinationAddImage(encoder, try XCTUnwrap(bitmap.makeImage()), metadata as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        let input = try XCTUnwrap(CGImageSourceCreateWithData(bytes as Data as CFData, nil))
        let before = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any])
        XCTAssertNotNil(before[kCGImagePropertyGPSDictionary])
        XCTAssertNotNil((bytes as Data).range(of: Data("private caption".utf8)))

        let attachment = try BugReportImage.sanitized(bytes as Data)
        let output = try XCTUnwrap(CGImageSourceCreateWithData(attachment.jpeg as CFData, nil))
        XCTAssertEqual(try XCTUnwrap(CGImageSourceGetType(output)) as String, "public.jpeg")
        let after = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(output, 0, nil) as? [CFString: Any])
        XCTAssertNil(after[kCGImagePropertyGPSDictionary])
        XCTAssertNil(attachment.jpeg.range(of: Data("private caption".utf8)))
        XCTAssertEqual(after[kCGImagePropertyOrientation] as? Int ?? 1, 1)
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(output, 0, nil))
        for image in [attachment.pixels, decoded] {
            XCTAssertEqual(image.width, 320)
            XCTAssertEqual(image.height, 2_560)
            let bottom = try XCTUnwrap(image.cropping(to: CGRect(x: 40, y: 2_000, width: 64, height: 64)))
            let sample = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            sample.draw(bottom, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            XCTAssertGreaterThan(try XCTUnwrap(sample.data).load(as: UInt8.self), 200)
        }
    }

    @MainActor func testInContextReportRespondsToShakeAndScreenshotWithoutStealingFocus() async throws {
        let window = try XCTUnwrap(UIApplication.activeKeyWindow)
        func prompts() -> [UIButton] {
            window.subviews.compactMap { $0 as? UIButton }.filter { $0.accessibilityIdentifier == "bug-report-shortcut" }
        }
        // Wait for UIKit to settle before dismissing or presenting again. Under
        // load, animation and first-time Photos setup can outlast a fixed sleep.
        let presenter = try XCTUnwrap(window.rootViewController)
        func waitForReport(visible: Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while ContinuousClock.now < deadline {
                let controller = presenter.presentedViewController
                if BugReportPresenter.shared.presented == visible,
                   (controller != nil) == visible,
                   controller?.isBeingPresented != true, controller?.isBeingDismissed != true,
                   controller?.transitionCoordinator == nil { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("The report presentation did not finish transitioning")
        }
        defer { BugReportShortcut.shared.hide() }
        window.motionEnded(.motionShake, with: nil)
        XCTAssertEqual(prompts().count, 1)
        XCTAssertEqual(prompts().first?.configuration?.title, "Report a Bug")
        BugReportShortcut.shared.hide()
        XCTAssertTrue(prompts().isEmpty)
        NotificationCenter.default.post(name: UIApplication.userDidTakeScreenshotNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.userDidTakeScreenshotNotification, object: nil)
        XCTAssertEqual(prompts().count, 1)
        XCTAssertTrue(window.isKeyWindow)
        XCTAssertFalse(BugReportPresenter.shared.presented)
        try XCTUnwrap(prompts().first).sendActions(for: .primaryActionTriggered)
        XCTAssertTrue(prompts().isEmpty)
        XCTAssertTrue(BugReportPresenter.shared.presented)
        try await waitForReport(visible: true)
        window.motionEnded(.motionShake, with: nil)
        XCTAssertTrue(prompts().isEmpty)
        BugReportPresenter.shared.close()
        try await waitForReport(visible: false)
        XCTAssertFalse(BugReportPresenter.shared.presented)

        // A reader can be closed by its own presenter, bypassing the report's Close button.
        BugReportPresenter.shared.present(in: window)
        try await waitForReport(visible: true)
        var top = try XCTUnwrap(window.rootViewController)
        while let next = top.presentedViewController { top = next }
        XCTAssertTrue(BugReportPresenter.shared.presented)
        top.dismiss(animated: false)
        try await waitForReport(visible: false)
        XCTAssertFalse(BugReportPresenter.shared.presented)
        window.motionEnded(.motionShake, with: nil)
        XCTAssertEqual(prompts().count, 1)
    }

    @MainActor func testReportCaptureUsesOnlyTheRequestedViewAndRefusesSecureInputs() async throws {
        // This can be the first test after launch. activeKeyWindow also returns
        // inactive windows, which the capture privacy check must reject.
        for _ in 0..<100 {
            if let window = UIApplication.activeKeyWindow, window.isKeyWindow,
               window.windowScene?.activationState == .foregroundActive { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let window = try XCTUnwrap(UIApplication.activeKeyWindow)
        XCTAssertTrue(window.isKeyWindow)
        XCTAssertEqual(window.windowScene?.activationState, .foregroundActive)
        let view = UIView(frame: CGRect(x: 5, y: 10, width: 80, height: 40))
        view.backgroundColor = .systemRed
        let source = BugReportSource(view)
        let detached = await source.capture()
        XCTAssertNil(detached)
        window.addSubview(view)
        defer { view.removeFromSuperview() }
        window.layoutIfNeeded()
        await Task.yield()
        let captured = await source.capture()
        let data = try XCTUnwrap(captured)
        let image = try BugReportImage.sanitized(data)
        XCTAssertEqual(image.pixels.width, 2 * image.pixels.height)
        let password = UITextField(frame: view.bounds)
        password.isSecureTextEntry = true
        view.addSubview(password)
        let secure = await source.capture()
        XCTAssertNil(secure)
        let wholeWindow = await BugReportSource(window).capture()
        XCTAssertNil(wholeWindow)
    }

    @MainActor func testEmailDescriptionCannotChangeBugReportRecipients() throws {
        var draft = BugReportDraft.current
        draft.description = "日本語 A+B &bcc=other@example.com#text\n?subject=wrong"
        let url = try XCTUnwrap(draft.mailURL)
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.path, BugReportDraft.recipient)
        XCTAssertNil(parts.fragment)
        XCTAssertEqual(parts.queryItems?.map(\.name), ["subject", "body"])
        XCTAssertEqual(parts.queryItems?.last?.value?.replacingOccurrences(of: "\r\n", with: "\n"), draft.body)
        XCTAssertTrue(url.absoluteString.contains("A%2BB"))
    }

    @MainActor func testSeiunBugReportUsesOnlyThePublishedRecipientAndVisibleDetails() throws {
        for area in BugReportDraft.Area.allCases {
            let draft = BugReportDraft(area: area, version: "1.2.0 (26)", device: "iPad · iPadOS 26.1")
            let url = try XCTUnwrap(draft.mailURL)
            let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.scheme, "mailto")
            XCTAssertNil(parts.host)
            XCTAssertNil(parts.fragment)
            XCTAssertEqual(parts.path, "ristachedragos@gmail.com")
            let items = try XCTUnwrap(parts.queryItems)
            XCTAssertEqual(items.map(\.name), ["subject", "body"])
            XCTAssertEqual(items.first?.value, "Seiun bug report – \(area.rawValue) – 1.2.0 (26)")
            let body = try XCTUnwrap(items.last?.value).replacingOccurrences(of: "\r\n", with: "\n")
            XCTAssertEqual(body, draft.body)
            XCTAssertEqual(body.components(separatedBy: "\n").filter { !$0.isEmpty }, [
                "What happened?", "What did you expect?", "How can I reproduce it?",
                "Seiun 1.2.0 (26) · \(area.rawValue)", "iPad · iPadOS 26.1"
            ])
        }
        XCTAssertEqual(BugReportDraft.current.version, DiagnosticsReport.installedVersion)
        XCTAssertEqual(SeiunWebsite.support.rawValue, "https://seiun.moe/support")
        XCTAssertEqual(SeiunWebsite.privacy.rawValue, "https://seiun.moe/privacy")
        XCTAssertEqual(SeiunWebsite.account.rawValue, "https://seiun.moe/book-sync?tab=sync")
    }

    /// iPadOS searches the screen for something to give the keyboard focus after every change on it.
    /// Each search went through every book on the shelf, found none that takes it and dropped
    /// several frames while the shelf scrolled. The iPhone has no such search.
    @MainActor func testTheShelfIsNotSearchedForKeyboardFocusBookByBook() async throws {
        let library = try BookStorage.getBooksDirectory(), prefix = "focus-\(UUID())-"
        var folders: [URL] = []
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        for index in 0..<40 {
            let folder = library.appendingPathComponent(prefix + "\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            folders.append(folder)
            try BookStorage.save(BookMetadata(title: "Focus \(index)", cover: nil, folder: folder.lastPathComponent, lastAccess: .now, contentType: .epub),
                                 inside: folder, as: FileNames.metadata)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow), window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: AnyView(BookshelfView(pendingImportURLs: .constant([]), pendingLookup: .constant(nil),
            pendingTab: .constant(nil), pendingTutorialBook: .constant(nil)).environment(UserConfig())))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.rootView = AnyView(EmptyView())
            window.isHidden = true
            previous?.makeKeyAndVisible()
        }
        func scroll(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.contentSize.height > scroll.bounds.height + 100 { return scroll }
            return view.subviews.lazy.compactMap(scroll(in:)).first
        }
        let deadline = Date().addingTimeInterval(20)
        while scroll(in: host.view) == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotNil(scroll(in: host.view), "the shelf must be full of books")
        try await Task.sleep(for: .milliseconds(500))
        guard let focus = UIFocusSystem.focusSystem(for: window) else {
            XCTAssertNotEqual(UIDevice.current.userInterfaceIdiom, .pad, "an iPad without a focus system proves nothing here")
            return
        }
        var searches: [Double] = []
        for _ in 0..<9 {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            focus.requestFocusUpdate(to: host.view)
            focus.updateFocusIfNeeded()
            searches.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1e6)
            try await Task.sleep(for: .milliseconds(20))
        }
        let median = searches.sorted()[4]
        print("a search for keyboard focus on the shelf takes \(String(format: "%.1f", median)) ms")
        XCTAssertLessThan(median, 10, "all searches: \(searches)")
    }

    func testSeiunIdentityAcceptsCurrentAndLegacyLinksAndBackupFormat() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(info["CFBundleDisplayName"] as? String, "Seiun")
        XCTAssertEqual(info["CFBundleName"] as? String, "Seiun")
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.ristache.seiun")
        XCTAssertEqual(ICloudStatisticsDatabase.containerID, "iCloud.com.ristache.seiun")
        let links = try XCTUnwrap(info["CFBundleURLTypes"] as? [[String: Any]])
        XCTAssertTrue(links.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains("seiun") == true })
        XCTAssertTrue(links.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains("suimanga") == true })

        let exports = try XCTUnwrap(info["UTExportedTypeDeclarations"] as? [[String: Any]])
        let backup = try XCTUnwrap(exports.first { $0["UTTypeIdentifier"] as? String == "com.ristache.seiun.backup" })
        XCTAssertEqual(backup["UTTypeDescription"] as? String, "Seiun Backup")
        let tags = try XCTUnwrap(backup["UTTypeTagSpecification"] as? [String: Any])
        XCTAssertEqual(tags["public.filename-extension"] as? [String], ["seiun", "suimanga"])
        for folder in ["Books", "Dictionaries"] {
            let name = BackupArchive.fileName(folder: folder)
            XCTAssertTrue(name.hasPrefix("\(folder)_"))
            XCTAssertTrue(name.hasSuffix(".seiun"))
        }
        let restoreTypes = BackupArchive.restoreTypes
        for ext in ["seiun", "suimanga", "hoshi"] {
            let type = try XCTUnwrap(UTType(filenameExtension: ext))
            XCTAssertTrue(restoreTypes.contains(type), ext)
        }
    }

    @MainActor func testPronunciationStartsLocalAndMigratesOnlyTheBundledService() throws {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "audioSources")
        defer {
            if let saved { defaults.set(saved, forKey: "audioSources") }
            else { defaults.removeObject(forKey: "audioSources") }
        }
        defaults.removeObject(forKey: "audioSources")
        XCTAssertTrue(UserConfig().enabledAudioSources.isEmpty)

        let custom = AudioSource(name: "My provider", url: "https://example.org/audio")
        let previous = AudioSource(name: "Default", url: "https://example.org/retired", isDefault: true)
        let retained = [custom, UserConfig.localAudioSource]
        defaults.set(try JSONEncoder().encode([previous] + retained), forKey: "audioSources")
        XCTAssertEqual(UserConfig().enabledAudioSources, retained.map(\.url))
        let data = try XCTUnwrap(defaults.data(forKey: "audioSources"))
        XCTAssertEqual(try JSONDecoder().decode([AudioSource].self, from: data).map(\.url), retained.map(\.url))
    }

    #if SEIUN_MAC_BUILD
    /// Exercise the app's launch path without a test-only call to Diagnostics.start.
    @MainActor func testPlaybackTraceStartsWithTheHostAndPersistsOnlyDecoderDiagnostics() async throws {
        let directory = DiagnosticsCollector.playbackDirectory
        XCTAssertEqual(directory.deletingLastPathComponent().standardizedFileURL.path,
                       FileManager.default.temporaryDirectory.standardizedFileURL.path)
        let secret = "private-\(UUID().uuidString).mkv"
        let playback = VideoPlaybackController()
        playback.movie = LocalMovie(id: secret, title: secret, bookmark: Data(), addedAt: Date())
        playback.logStatus("playback.test_output")
        Diagnostics.record("study.test_lookup")
        let report = try await Diagnostics.report()
        let text = String(decoding: report, as: UTF8.self)
        XCTAssertFalse(text.contains(secret))
        XCTAssertFalse(text.contains("study.test_lookup"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("events-0.jsonl").path))
        let line = try XCTUnwrap(text.split(separator: "\n").last { $0.contains("playback.test_output") })
        let entry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        let fields = try XCTUnwrap(entry["fields"] as? [String: String])
        XCTAssertNil(fields["movie"])
        XCTAssertEqual(fields["movie_present"], "true")
        XCTAssertEqual(fields["decoded_frames"], String(playback.decodedPictures))
        XCTAssertEqual(fields["submitted_frames"], String(playback.displayedPictures))
        XCTAssertEqual(fields["played_audio"], String(playback.playedAudioBuffers))
    }

    #endif
    /// Settings → Diagnostics keeps a bounded record on the device, and reports a run that was
    /// still in front when it ended: iOS moves an app to the background before it quits it.
    func testDiagnosticsKeepTheNewestOfEachKindAndReportARunThatEndedInFront() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("diagnostics-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let log = DiagnosticsLog(directory: directory)
        for index in 0..<12 {
            log.record(DiagnosticEvent(kind: .crash, time: start.addingTimeInterval(Double(index)), version: "1.0 (1)", title: "crash \(index)"))
        }
        log.record(DiagnosticEvent(kind: .hang, time: start, version: "1.0 (1)", title: "hang"))
        var events = await log.events()
        XCTAssertEqual(events.filter { $0.kind == .crash }.map(\.title), (2..<12).reversed().map { "crash \($0)" })
        XCTAssertEqual(events.filter { $0.kind == .hang }.count, 1)

        // Opened, brought to the front, and never seen leaving it.
        log.beginSession(version: "1.0 (1)", now: start.addingTimeInterval(100))
        log.sessionMoved(foreground: true, now: start.addingTimeInterval(101))
        _ = await log.events() // Each launch has its own writer; let this one finish first.
        let relaunched = DiagnosticsLog(directory: directory)
        relaunched.beginSession(version: "1.1 (2)", now: start.addingTimeInterval(500))
        events = await relaunched.events()
        let exit = try XCTUnwrap(events.first { $0.kind == .unexpectedExit })
        XCTAssertEqual(exit.version, "1.0 (1)")
        XCTAssertEqual(exit.time, start.addingTimeInterval(101))
        XCTAssertTrue(exit.details.contains("Next opened: \(DiagnosticsReport.stamp(start.addingTimeInterval(500)))"))

        // Locked, switched away from or closed from the app switcher: an ordinary ending.
        relaunched.sessionMoved(foreground: true, now: start.addingTimeInterval(501))
        relaunched.sessionMoved(foreground: false, now: start.addingTimeInterval(502))
        _ = await relaunched.events()
        let third = DiagnosticsLog(directory: directory)
        third.beginSession(version: "1.1 (2)", now: start.addingTimeInterval(900))
        events = await third.events()
        XCTAssertEqual(events.filter { $0.kind == .unexpectedExit }.count, 1)
    }

    func testDiagnosticsReportNamesTheBlamedThreadAndBoundsLongTraces() async throws {
        let tree = Data("""
        {"callStackPerThread": true, "callStacks": [
          {"threadAttributed": false, "callStackRootFrames": [{"binaryName": "other", "address": 1, "offsetIntoBinaryTextSegment": 1, "binaryUUID": "A"}]},
          {"threadAttributed": true, "callStackRootFrames": [
            {"binaryName": "libswiftCore.dylib", "address": 6917529027641081856, "offsetIntoBinaryTextSegment": 123, "binaryUUID": "B",
             "subFrames": [{"binaryName": "Hoshi Reader", "address": 4096, "offsetIntoBinaryTextSegment": 45, "binaryUUID": "C",
                            "subFrames": [{"binaryName": "dyld", "address": 16, "offsetIntoBinaryTextSegment": 6, "binaryUUID": "D"}]}]}]}]}
        """.utf8)
        XCTAssertEqual(DiagnosticsReport.trace(fromCallStackTree: tree), """
        0  libswiftCore.dylib  0x6000000000000000  +123  B
        1  Hoshi Reader  0x1000  +45  C
        2  dyld  0x10  +6  D
        """)
        XCTAssertEqual(DiagnosticsReport.trace(fromCallStackTree: tree, frameLimit: 2)?.components(separatedBy: "\n").count, 2)
        XCTAssertNil(DiagnosticsReport.trace(fromCallStackTree: Data("not json".utf8)))
        XCTAssertEqual(DiagnosticsReport.crashTitle(exceptionType: 1, signal: 11), "EXC_BAD_ACCESS (SIGSEGV)")
        XCTAssertEqual(DiagnosticsReport.crashTitle(exceptionType: nil, signal: 6), "SIGABRT")
        XCTAssertEqual(DiagnosticsReport.crashTitle(exceptionType: 99, signal: nil), "Exception 99")
        XCTAssertEqual(DiagnosticsReport.exitLines(foreground: [("closed normally", 3), ("memory limit", 0)], background: [("memory needed by other apps", 2)]),
                       ["Open, closed normally: 3", "In the background, memory needed by other apps: 2"])

        let long = String(repeating: "a", count: 20_000) + String(repeating: "z", count: 20_000)
        let bounded = DiagnosticsReport.bounded(long)
        XCTAssertTrue(bounded.hasPrefix(String(repeating: "a", count: 6_000) + "\n[trace truncated"))
        XCTAssertTrue(bounded.hasSuffix(String(repeating: "z", count: 6_000)))
        XCTAssertEqual(DiagnosticsReport.bounded("short"), "short")

        // An uncaught exception is written as the app goes down; only the newest five are kept.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("crashes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<7 {
            XCTAssertNotNil(DiagnosticsLog.saveCapturedCrash(name: "NSRangeException", reason: "index \(index) beyond bounds", symbols: ["0 CoreFoundation", "1 Hoshi Reader"],
                                                             header: ["Version: 1.0 (1)"], time: start.addingTimeInterval(Double(index)), in: directory))
        }
        let captured = DiagnosticsLog.capturedCrashes(in: directory)
        XCTAssertEqual(captured.map(\.time), (2..<7).reversed().map { start.addingTimeInterval(Double($0)) })
        let crash = try XCTUnwrap(captured.first)
        XCTAssertTrue(crash.text.hasPrefix("Captured Seiun crash\n"))
        XCTAssertTrue(crash.text.contains("Reason: index 6 beyond bounds\n\n0 CoreFoundation\n1 Hoshi Reader"))

        let app = DiagnosticsReport.App(bundle: "com.example.hoshi", version: "1.0 (1)", system: "27.0.0", device: "iPad14,1")
        XCTAssertTrue(DiagnosticsReport(app: app).text.contains("Nothing has been recorded."))
        let report = DiagnosticsReport(app: app, capturedCrashes: Array(captured.prefix(1)), events: [
            DiagnosticEvent(kind: .pageProcess, time: start, version: "1.0 (1)", title: "Manga page process ended", details: ["On screen: yes"]),
            DiagnosticEvent(kind: .crash, time: start, version: "1.0 (1)", title: "EXC_CRASH (SIGABRT)", details: ["iOS: 27.0"], trace: long)])
        XCTAssertEqual(report.sections.map { String($0.prefix(while: { $0 != "\n" })) },
                       ["Seiun Diagnostics", "Captured Crash 1", "Crash 1", "Page Restart 1"])
        XCTAssertTrue(report.sections[0].hasSuffix("Bundle: com.example.hoshi\nVersion: 1.0 (1)\niOS: 27.0.0\nDevice: iPad14,1"))
        XCTAssertTrue(report.sections[2].contains("Time: 2027-01-15T08:00:00Z\nVersion: 1.0 (1)\nEXC_CRASH (SIGABRT)\niOS: 27.0\nTrace:\naaaa"))
        XCTAssertTrue(report.sections[2].contains("[trace truncated"))
        XCTAssertFalse(report.text.contains("Nothing has been recorded."))
        let filename = DiagnosticsReport.fileName(now: start)
        XCTAssertEqual(filename, "seiun-diagnostics-20270115-080000.txt")
        XCTAssertTrue(StorageCleanup.isAppTemporary(filename))
        XCTAssertTrue(StorageCleanup.isAppTemporary("sui-manga-diagnostics-20270115-080000.txt"))
    }

    /// Storage Cleanup offers only files the app is known to leave behind, never one written
    /// recently enough to belong to running work, and removes only what still qualifies.
    func testStorageCleanupOffersOnlyTheAppsOwnIdleLeftovers() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cleanup-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let temporary = root.appendingPathComponent("tmp"), books = root.appendingPathComponent("Books")
        let dictionaries = root.appendingPathComponent("Dictionaries"), received = root.appendingPathComponent("Inbox")
        let now = Date(), old = now.addingTimeInterval(-3600)
        func make(_ url: URL, bytes: Int = 10, modified: Date) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: bytes).write(to: url)
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        let restore = temporary.appendingPathComponent("hoshi-restore-1")
        try make(restore.appendingPathComponent("Books/a/metadata.json"), bytes: 100, modified: old)
        try make(restore.appendingPathComponent("Books/a/cover.jpg"), bytes: 200, modified: old)
        for folder in [restore, restore.appendingPathComponent("Books"), restore.appendingPathComponent("Books/a")] {
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: folder.path)
        }
        let export = temporary.appendingPathComponent("Books_2026-11-10_10-00-00.hoshi")
        try make(export, bytes: 1000, modified: old)
        let copy = temporary.appendingPathComponent("\(UUID().uuidString).epub")
        try make(copy, bytes: 50, modified: old)
        let running = temporary.appendingPathComponent("hoshi-sync-stage-2")
        try make(running.appendingPathComponent("page.jpg"), modified: now.addingTimeInterval(-30))
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: running.path)
        let foreign = temporary.appendingPathComponent("WebKit/MediaCache/clip")
        try make(foreign, modified: old)
        let system = temporary.appendingPathComponent("CFNetworkDownload_abc.tmp")
        try make(system, modified: old)
        let manga = books.appendingPathComponent(".MokuroImport-1/pages/1.jpg")
        try make(manga, bytes: 300, modified: old)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: manga.deletingLastPathComponent().path)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: manga.deletingLastPathComponent().deletingLastPathComponent().path)
        // What a closed app leaves of an import, a link download, a sync and a deletion.
        let leftovers = [temporary.appendingPathComponent("EPUB-1"), temporary.appendingPathComponent("anki-backup-1"),
                         books.appendingPathComponent(".hoshi-sync-import-1"), books.appendingPathComponent(".hoshi-sync-update-1"),
                         books.appendingPathComponent(".hoshi-deleted-1")]
        let links = temporary.appendingPathComponent("MokuroLinks")
        let staleLink = links.appendingPathComponent("stale"), waitingLink = links.appendingPathComponent("waiting")
        for (folder, modified) in leftovers.map({ ($0, old) }) + [(staleLink, now.addingTimeInterval(-2 * 86_400)), (waitingLink, old)] {
            try make(folder.appendingPathComponent("page.jpg"), bytes: 1, modified: modified)
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: folder.path)
        }
        // Sync's rollback copy of a book is never offered.
        let rollback = books.appendingPathComponent(".hoshi-sync-backup-1/page.jpg")
        try make(rollback, modified: old)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: rollback.deletingLastPathComponent().path)
        let book = books.appendingPathComponent("A Book/metadata.json")
        try make(book, modified: old)
        let hidden = books.appendingPathComponent(".hack/metadata.json")
        try make(hidden, modified: old)
        let dictionary = dictionaries.appendingPathComponent("Term/.import-1/index.json")
        try make(dictionary, bytes: 40, modified: old)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: dictionary.deletingLastPathComponent().path)
        let installed = dictionaries.appendingPathComponent("Term/JMdict/index.json")
        try make(installed, modified: old)
        let waiting = received.appendingPathComponent("volume.cbz")
        try make(waiting, modified: old)
        let stale = received.appendingPathComponent("old.epub")
        try make(stale, bytes: 70, modified: now.addingTimeInterval(-2 * 86_400))

        let cleanup = StorageCleanup(temporary: temporary, books: books, dictionaries: dictionaries, received: received, now: now)
        let shown = cleanup.scan()
        XCTAssertEqual(shown.map(\.id), [.temporary, .imports, .received])
        XCTAssertEqual(Set(shown[0].targets.map(\.lastPathComponent)), [restore.lastPathComponent, export.lastPathComponent, copy.lastPathComponent, "EPUB-1", "anki-backup-1", "stale"])
        XCTAssertEqual(shown[0].size, 1353)
        XCTAssertEqual(shown[0].count, 7)
        XCTAssertEqual(shown[1].size, 343)
        XCTAssertEqual(shown[1].count, 5)
        XCTAssertEqual(shown[2].targets.map(\.lastPathComponent), ["old.epub"])

        // An import picked the export up again while the list was on screen.
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: export.path)
        let after = cleanup.clean(shown)
        XCTAssertEqual(after, [])
        for kept in [export, running.appendingPathComponent("page.jpg"), foreign, system, book, hidden, installed, waiting, waitingLink, rollback] {
            XCTAssertTrue(fm.fileExists(atPath: kept.path), kept.lastPathComponent)
        }
        for removed in [restore, copy, manga.deletingLastPathComponent().deletingLastPathComponent(), dictionary.deletingLastPathComponent(), stale, staleLink] + leftovers {
            XCTAssertFalse(fm.fileExists(atPath: removed.path), removed.lastPathComponent)
        }
        XCTAssertTrue(StorageCleanup.isAppTemporary("recording-restore-123.mp3"))
        XCTAssertTrue(StorageCleanup.isAppTemporary("recording-backup-123.json"))
        XCTAssertTrue(StorageCleanup.isAppTemporary("hoshi-picture-123.png"))
        for ext in ["seiun", "suimanga", "hoshi"] {
            XCTAssertTrue(StorageCleanup.isAppTemporary("Books_2026-11-10_10-00-00.\(ext)"))
        }
        XCTAssertFalse(StorageCleanup.isAppTemporary("Books_2026-11-10_10-00-00.seiun.partial"))
        XCTAssertFalse(StorageCleanup.isAppTemporary("CFNetworkDownload_abc.tmp"))
    }

    /// AnkiMobile and the app's own pages fetch a card's cover and audio through localhost. The
    /// server listens on the loopback interface only and must still answer there.
    @MainActor func testLocalFileServerAnswersOnLocalhost() async throws {
        let clip = Data("sasayaki-clip".utf8)
        let link = LocalFileServer.shared.serveSound(clip, extension: "m4a")
        defer { LocalFileServer.shared.clearMedia() }
        let url = try XCTUnwrap(URL(string: link))
        XCTAssertEqual(url.host, "localhost")
        XCTAssertEqual(url.port, Int(LocalFileServer.port))
        XCTAssertEqual(url.pathExtension, "m4a")
        var received: Data?, status = 0
        // The listener may need a moment, or a retry when its port was just released.
        for _ in 0..<40 where received == nil {
            var request = URLRequest(url: url); request.timeoutInterval = 2
            if let (data, response) = try? await URLSession.shared.data(for: request) {
                received = data; status = (response as? HTTPURLResponse)?.statusCode ?? 0
            } else { try await Task.sleep(for: .milliseconds(150)) }
        }
        XCTAssertEqual(status, 200)
        XCTAssertEqual(received, clip)
    }
    @MainActor func testMangaSchemeProxyRoutesLateStopsToOriginalReceiverAndRetiresCompletedTasks() {
        let proxy = MangaImageSchemeProxy(), webView = WKWebView(frame: .zero)
        var original: MangaSchemeReceiverFixture? = MangaSchemeReceiverFixture()
        weak let releasedOriginal = original
        let next = MangaSchemeReceiverFixture(), pending = MangaSchemeTaskFixture(), completed = MangaSchemeTaskFixture()
        proxy.receiver = original
        proxy.webView(webView, start: pending)
        proxy.receiver = next
        proxy.webView(webView, stop: pending)
        XCTAssertEqual(original?.starts, 1)
        XCTAssertEqual(original?.stops, 1, "a prior reader's cancellation must reach its original coordinator")
        XCTAssertEqual(next.stops, 0)

        proxy.receiver = original
        proxy.webView(webView, start: completed)
        proxy.complete(completed)
        proxy.receiver = next
        proxy.webView(webView, stop: completed)
        XCTAssertEqual(original?.starts, 2)
        XCTAssertEqual(original?.stops, 1, "terminal completion retires routing even if WebKit later sends stop")
        XCTAssertEqual(next.stops, 0)
        original = nil
        XCTAssertNil(releasedOriginal, "the reusable configuration cannot retain the previous coordinator")
    }

    @MainActor func testMangaWebViewPoolReusesCleanViewsAndKeepsActiveReadersIndependent() {
        let pool = MangaWebViewPreloader()
        defer { pool.discardIdle() }
        pool.warmup()
        let first = pool.take()
        var previousReader: MangaSchemeReceiverFixture? = MangaSchemeReceiverFixture()
        weak let releasedReader = previousReader
        var arrows = 0
        first.schemeHandler.receiver = previousReader
        first.webView.onArrowLeft = { arrows += 1 }
        first.webView.onArrowRight = { arrows += 1 }
        first.webView.navigationDelegate = previousReader
        first.webView.uiDelegate = previousReader
        first.webView.scrollView.delegate = previousReader
        first.webView.configuration.userContentController.add(previousReader!, name: "previousReader")
        first.webView.configuration.userContentController.addUserScript(WKUserScript(
            source: "window.previousReader = true", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        pool.discardIdle()
        XCTAssertTrue(first.schemeHandler.receiver === previousReader)
        first.webView.onArrowLeft?()
        XCTAssertEqual(arrows, 1, "discarding the idle pool must not dismantle a checked-out reader")

        pool.recycle(first)
        previousReader = nil
        XCTAssertNil(releasedReader, "script handlers must not retain a closed reader")
        XCTAssertNil(first.schemeHandler.receiver)
        XCTAssertNil(first.webView.onArrowLeft)
        XCTAssertNil(first.webView.onArrowRight)
        XCTAssertNil(first.webView.navigationDelegate)
        XCTAssertNil(first.webView.uiDelegate)
        XCTAssertNil(first.webView.scrollView.delegate)
        XCTAssertTrue(first.webView.configuration.userContentController.userScripts.isEmpty)
        XCTAssertTrue(first.webView.isHidden)

        let reused = pool.take()
        XCTAssertTrue(reused.webView === first.webView)
        let concurrent = pool.take()
        XCTAssertFalse(concurrent.webView === reused.webView, "two readers cannot share one live WebView")
        pool.recycle(reused)
        pool.recycle(concurrent)
        let final = pool.take()
        XCTAssertTrue(final.webView === concurrent.webView, "only the last active reader supplies the next idle checkout")
        pool.recycle(final)
        pool.discardIdle()
        let fresh = pool.take()
        XCTAssertFalse(fresh.webView === final.webView, "an explicitly discarded idle view is not reused")
        pool.recycle(fresh)
    }

    @MainActor func testTutorialReplayStartsAtGreetingAndBooksStillResumes() async throws {
        let (root, book) = try mangaOpenFixture()
        let key = "seiun.welcomeManga.installation"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }

        func openingPage(replay: Bool) async -> Int {
            let model = MangaReaderViewModel(metadata: book, replayTutorial: replay)
            defer { model.cancelPreload(); model.usage?.close() }
            await model.load(controller: MangaWebViewController(), userConfig: UserConfig(), bookmarkRefresh: { _ in })
            XCTAssertTrue(model.isReady)
            let page = model.pageIndex
            model.reloadAfterHttpBookmark()
            XCTAssertEqual(model.pageIndex, page)
            return page
        }

        let unregistered = await openingPage(replay: true)
        XCTAssertEqual(unregistered, 1, "A reader-owned copy keeps its bookmark.")
        let images = root.appendingPathComponent(FileNames.mokuroImages)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        for index in 1...3 {
            try Data([UInt8(index)]).write(to: images.appendingPathComponent("page-\(index).jpg"))
        }
        WelcomeManga.register(id: book.id, root: root)
        let tutorial = await openingPage(replay: true)
        XCTAssertEqual(tutorial, 0)
        XCTAssertEqual(BookStorage.loadBookmark(root: root)?.chapterIndex, 1)
        let bookshelf = await openingPage(replay: false)
        XCTAssertEqual(bookshelf, 1)
    }

    @MainActor func testLocalMangaReadinessAndFirstDocumentDoNotWaitForBookmarkRefresh() async throws {
        let (root, book) = try mangaOpenFixture(), refresh = MangaOpenRefreshGate()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = MangaReaderViewModel(metadata: book), controller = MangaWebViewController(), preferences = UserConfig()
        defer { model.cancelPreload(); model.usage?.close() }
        let ready = expectation(description: "local manga opens while refresh is suspended")
        let opening = Task { @MainActor in
            await model.load(controller: controller, userConfig: preferences, bookmarkRefresh: { _ in await refresh.pauseOnce() })
            model.renderCurrentPage(controller: controller, screenSize: CGSize(width: 744, height: 1133), userConfig: preferences)
            ready.fulfill()
        }
        await refresh.waitUntilPaused()
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertTrue(model.isReady)
        XCTAssertEqual(model.pageIndex, 1)
        XCTAssertNil(model.errorMessage)
        // This is document preparation, before the separate UI first-paint check. The remote
        // refresh remains suspended throughout both parsing and the initial render request.
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while controller.loadToken == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(controller.loadToken, 0)
        XCTAssertEqual(BookStorage.loadBookmark(root: root)?.chapterIndex, 1,
                       "the initial render must not create a newer local navigation")
        await refresh.release()
        await opening.value
    }

    /// Unfolding, rotating or switching to two pages on the page before the last shows the last
    /// page too. There is no further page to turn to, so that has to finish the book.
    @MainActor func testShowingTheLastSpreadByUnfoldingFinishesAManga() async throws {
        let (root, book) = try mangaOpenFixture()
        let model = MangaReaderViewModel(metadata: book), controller = MangaWebViewController()
        defer { model.cancelPreload(); model.usage?.close(); model.twoPageEnabled = false }
        await model.load(controller: controller, userConfig: UserConfig(), bookmarkRefresh: { _ in })
        model.twoPageEnabled = true
        model.isLandscape = false
        model.goToPage(4)
        XCTAssertEqual(BookStorage.loadBookmark(root: root)?.characterCount, 5)
        // What MangaReaderView does when its size changes.
        model.viewportSize = CGSize(width: 951, height: 669)
        model.isLandscape = true
        model.renderCurrentPage(controller: controller, screenSize: CGSize(width: 951, height: 669), userConfig: UserConfig())
        XCTAssertEqual(BookStorage.loadBookmark(root: root)?.characterCount, 5, "Turning the device alone moves nothing.")
        // Turning on has nowhere to go: pages 5 and 6 of 6 are both on screen.
        model.navigate(.forward)
        XCTAssertEqual(model.pageIndex, 4)
        model.flushPendingBookmark()
        let bookmark = try XCTUnwrap(BookStorage.loadBookmark(root: root))
        XCTAssertEqual(bookmark.characterCount, 6)
        XCTAssertTrue(StatisticsMath.isFinished(bookmark: bookmark, info: BookInfo(characterCount: 6, chapterInfo: [:]), isManga: true))
    }

    /// Both pages of the last spread are on screen, so a book left there has been finished, as it
    /// is on its last page in one-page mode. It keeps reopening at the page it was left on.
    @MainActor func testLastSpreadFinishesAMangaInTwoPageMode() async throws {
        let (root, book) = try mangaOpenFixture()
        let model = MangaReaderViewModel(metadata: book), controller = MangaWebViewController()
        defer { model.cancelPreload(); model.usage?.close(); model.twoPageEnabled = false }
        await model.load(controller: controller, userConfig: UserConfig(), bookmarkRefresh: { _ in })
        XCTAssertEqual(model.pageCount, 6)
        let info = BookInfo(characterCount: 6, chapterInfo: [:])
        func saved(_ page: Int) throws -> Bookmark {
            model.goToPage(page)
            let bookmark = try XCTUnwrap(BookStorage.loadBookmark(root: root))
            XCTAssertEqual(bookmark.chapterIndex, page, "the page to reopen at")
            return bookmark
        }
        model.twoPageEnabled = true
        model.isLandscape = true
        let middle = try saved(2)
        XCTAssertEqual(middle.characterCount, 3)
        XCTAssertFalse(StatisticsMath.isFinished(bookmark: middle, info: info, isManga: true))
        let last = try saved(4)
        XCTAssertEqual(last.characterCount, 6)
        XCTAssertEqual(last.progress, 1)
        XCTAssertTrue(StatisticsMath.isFinished(bookmark: last, info: info, isManga: true))

        // The same page alone on a portrait screen leaves one to read.
        _ = try saved(2)
        model.isLandscape = false
        let alone = try saved(4)
        XCTAssertEqual(alone.characterCount, 5)
        XCTAssertFalse(StatisticsMath.isFinished(bookmark: alone, info: info, isManga: true))
    }

    @MainActor func testLateBookmarkMapMovesAnAlreadyReadyMangaToItsRemoteWinner() async throws {
        try await assertLateMangaBookmark(navigateBeforeRefresh: false)
    }

    @MainActor func testMangaNavigationDuringOpeningRefreshWinsOverAnOlderRemoteBookmark() async throws {
        try await assertLateMangaBookmark(navigateBeforeRefresh: true)
    }

    @MainActor private func mangaOpenFixture() throws -> (URL, BookMetadata) {
        let folder = "MangaStartupTest-\(UUID().uuidString)"
        let root = try BookStorage.getBooksDirectory().appendingPathComponent(folder, isDirectory: true)
        let book = BookMetadata(title: "Synthetic manga startup fixture", cover: nil, folder: folder,
                                lastAccess: .distantPast, contentType: .mokuro, syncId: "startup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try BookStorage.save(book, inside: root, as: FileNames.metadata)
        let pages: [[String: Any]] = (0..<6).map { index in
            ["img_path": "images/\(index).png", "img_width": 744, "img_height": 1133, "blocks": []]
        }
        try JSONSerialization.data(withJSONObject: ["title": "Fixture", "pages": pages])
            .write(to: root.appendingPathComponent(FileNames.mokuro))
        try BookStorage.save(Bookmark(chapterIndex: 1, progress: 2.0 / 6, characterCount: 2,
                                     lastModified: Date().addingTimeInterval(-120)), inside: root, as: FileNames.bookmark)
        let journal = ReadingPositionRepository.journalURL(book.syncId!, in: ReadingPositionRepository.shared.directory)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: journal)
        }
        return (root, book)
    }

    @MainActor private func assertLateMangaBookmark(navigateBeforeRefresh: Bool) async throws {
        let (root, book) = try mangaOpenFixture(), refresh = MangaOpenRefreshGate()
        let suite = "MangaStartupMaps.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let settings = HttpSyncSettingsStore(defaults: defaults), previousToken = settings.token
        defer { settings.token = previousToken; defaults.removePersistentDomain(forName: suite) }
        settings.baseURL = "http://localhost"
        settings.token = "manga-startup-fixture"
        let remote = Bookmark(chapterIndex: 5, progress: 1, characterCount: 6,
                              lastModified: Date().addingTimeInterval(-60)).toBlob()
        let transport = try MangaOpenKV(bookId: book.syncId!, bookmark: remote, gate: refresh)
        let stateDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("MangaStartupState-\(UUID())")
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        // Keep the manager's outbox/cache isolated while both it and the real reader resolve
        // the same fixture bytes. The scan contains this test's book alone.
        try FileManager.default.createSymbolicLink(at: stateDirectory.appendingPathComponent(book.folder!), withDestinationURL: root)
        let exchange = HttpSyncBatchState(booksDirectory: stateDirectory, scanLibrary: { _ in
            let bookmark = (try? Data(contentsOf: root.appendingPathComponent(FileNames.bookmark)))
                .flatMap { try? JSONDecoder().decode(Bookmark.self, from: $0) }
            return HttpSyncLocalLibrary(books: [.init(metadata: book, root: root, bookmark: bookmark,
                bookmarkModified: nil, payloadSha: nil, payloadDirty: false)])
        })
        let manager = HttpSyncManager(settings: settings, batchState: exchange, mapTransportFactory: { _ in transport },
                                      positionHistoryExchange: { _, _, _, _ in }, pollCompanionLanes: false)
        manager.suspendPolling()
        let model = MangaReaderViewModel(metadata: book), controller = MangaWebViewController()
        defer { model.cancelPreload(); model.usage?.close() }
        let ready = expectation(description: "manga ready before late map arrives")
        let refreshed = expectation(description: "opening bookmark refresh completed")
        let opening = Task { @MainActor in
            await model.load(controller: controller, userConfig: UserConfig(), bookmarkRefresh: { metadata in
                await manager.syncBookmarksBeforeReading(book: metadata)
                refreshed.fulfill()
            })
            ready.fulfill()
        }
        await refresh.waitUntilPaused()
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertTrue(model.isReady)
        XCTAssertEqual(model.pageIndex, 1)
        if navigateBeforeRefresh {
            model.goToPage(3)
            XCTAssertEqual(BookStorage.loadBookmark(root: root)?.chapterIndex, 3)
        }
        let applied = navigateBeforeRefresh ? nil : expectation(forNotification: .httpSyncBookmarkApplied, object: nil) { note in
            note.userInfo?["syncId"] as? String == book.syncId
        }
        await refresh.release()
        if let applied { await fulfillment(of: [applied], timeout: 3) }
        await fulfillment(of: [refreshed], timeout: 3)
        await manager.flushBookmarkSync()
        await opening.value
        // The reader's notification handler invokes this same reload after the real map merge.
        model.reloadAfterHttpBookmark()
        let expectedPage = navigateBeforeRefresh ? 3 : 5
        XCTAssertEqual(model.pageIndex, expectedPage)
        XCTAssertEqual(BookStorage.loadBookmark(root: root)?.chapterIndex, expectedPage)
        if navigateBeforeRefresh {
            let uploaded = try await transport.uploadedPage()
            XCTAssertEqual(uploaded, 3, "late refresh must upload the newer local turn, not replay remote page 5")
        }
    }

    @MainActor func testMangaStartupTraceUsesMonotonicStagesAndFreezesAtFirstVisible() {
        var now = 100.0, lines: [String] = []
        let trace = MangaStartupTrace(enabled: true, clock: { now }, output: { lines.append($0) })
        now = 100.025
        trace.mark("parse_ready")
        now = 100.125
        trace.mark("document_loaded")
        now = 100.225
        trace.finish()
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].contains("stage=parse_ready elapsed_ms=25.000 delta_ms=25.000"))
        XCTAssertTrue(lines[1].contains("stage=document_loaded elapsed_ms=125.000 delta_ms=100.000"))
        XCTAssertTrue(lines[2].contains("stage=first_visible elapsed_ms=225.000 delta_ms=100.000"))
        XCTAssertEqual(trace.firstVisibleMilliseconds ?? -1, 225, accuracy: 0.001)
        XCTAssertTrue(trace.isFinished)
        now = 200
        trace.mark("late_document")
        trace.finish()
        XCTAssertEqual(lines.count, 3, "a stale completion or later turn cannot rewrite startup evidence")
        XCTAssertEqual(trace.elapsedMilliseconds, 225, accuracy: 0.001)
    }

    @MainActor func testMangaStartupTraceDisabledHasNoClockOrOutputWork() {
        var reads = 0, lines: [String] = []
        let trace = MangaStartupTrace(enabled: false, clock: { reads += 1; return 100 }, output: { lines.append($0) })
        trace.mark("parse_ready")
        trace.finish()
        XCTAssertEqual(trace.elapsedMilliseconds, 0)
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(lines.isEmpty)
        XCTAssertNil(trace.firstVisibleMilliseconds)
    }

    @MainActor func testMangaStartupTraceBoundsRepeatedStagesAndRejectsFreeFormValues() {
        var lines: [String] = []
        let trace = MangaStartupTrace(enabled: true, clock: { 100 }, output: { lines.append($0) })
        for _ in 0..<1000 { trace.mark("same_stage") }
        trace.mark("a title / private/path")
        trace.mark("https://example.test?token=secret")
        XCTAssertEqual(lines.count, 1)
        for index in 0..<1000 { trace.mark("stage_\(index)") }
        trace.finish()
        XCTAssertEqual(lines.count, MangaStartupTrace.maximumStages)
        XCTAssertTrue(lines.last?.contains("stage=first_visible") == true,
                      "the bounded event budget always preserves the real completion")
    }

    func testDenseProgressSamplesKeepStartsCompletionRetriesAndBoundUIWork() {
        let throttle = HttpSyncProgressThrottle()
        var updates = 0
        for byte in 0...10_000 {
            if throttle.shouldPublish(.init(key: "book", uploading: false, completed: Int64(byte), total: 10_000),
                                      now: Double(byte) / 10_000) { updates += 1 }
        }
        XCTAssertLessThanOrEqual(updates, 12)
        XCTAssertTrue(throttle.shouldPublish(.init(key: "book", uploading: false, completed: 0, total: 10_000), now: 1.001))
        XCTAssertTrue(throttle.shouldPublish(.init(key: "next", uploading: false, completed: 0, total: 10_000), now: 1.002))
        XCTAssertTrue(throttle.shouldPublish(.init(key: "next", uploading: false, completed: 10_000, total: 10_000), now: 1.003))
        XCTAssertFalse(throttle.shouldPublish(.init(key: "next", uploading: false, completed: 10_000, total: 10_000), now: 1.004))
    }

    @MainActor func testRepeatedPodcastValidationLeavesMarkerUntouchedAndCanRevalidate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = PodcastFiles(root: root), account = String(repeating: "a", count: 64)
        files.validatedAccount = account
        let marker = root.appendingPathComponent("validated-account")
        let fixed = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: fixed], ofItemAtPath: marker.path)
        files.validatedAccount = account
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: marker.path)[.modificationDate] as? Date, fixed)
        XCTAssertEqual(files.validatedAccount, account)
        files.validatedAccount = nil
        XCTAssertNil(files.validatedAccount)
        files.validatedAccount = account
        XCTAssertEqual(files.validatedAccount, account)
    }

    @MainActor func testReturningToTheSameEndpointInvalidatesOldConnectionSnapshots() {
        let suite = "ConnectionGeneration.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = HttpSyncSettingsStore(defaults: defaults)
        settings.baseURL = "https://first.example"
        let first = settings.currentConfig().generation
        settings.baseURL = "https://second.example"
        settings.baseURL = "https://first.example"
        XCTAssertGreaterThan(settings.currentConfig().generation, first)
    }

    @MainActor func testAbsentCoversBackOffButNewArchivesAndLaterBackfillRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HttpSyncCloudBooks(directory: root), kv = MissingCoverKV()
        let first = HttpSyncPayloadManifest(sha256: "sha256:" + String(repeating: "a", count: 64), sizeBytes: 10, originalName: "book.cbz", format: .mokuro)
        store.recordListed(syncId: "book", manifest: first, shelfName: nil)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        await store.fetchMissingCovers(transport: kv, now: now)
        await store.fetchMissingCovers(transport: kv, now: now.addingTimeInterval(1))
        var count = await kv.gets
        XCTAssertEqual(count, 1)
        await store.fetchMissingCovers(transport: kv, now: now.addingTimeInterval(301))
        count = await kv.gets
        XCTAssertEqual(count, 2, "a later server backfill remains discoverable")
        let second = HttpSyncPayloadManifest(sha256: "sha256:" + String(repeating: "b", count: 64), sizeBytes: 10, originalName: "book.cbz", format: .mokuro)
        store.recordListed(syncId: "book", manifest: second, shelfName: nil)
        await store.fetchMissingCovers(transport: kv, now: now.addingTimeInterval(302))
        count = await kv.gets
        XCTAssertEqual(count, 3, "a changed archive bypasses old negative cache")
        store.activateScope(config: .init(baseURL: "https://example.test", token: "changed"))
        store.recordListed(syncId: "book", manifest: second, shelfName: nil)
        await store.fetchMissingCovers(transport: kv, now: now.addingTimeInterval(303))
        count = await kv.gets
        XCTAssertEqual(count, 4, "another account never inherits negative cache")
    }
}

@MainActor private final class MangaSchemeTaskFixture: NSObject, WKURLSchemeTask {
    let request = URLRequest(url: URL(string: "hoshi-img://manga/fixture.png")!)
    func didReceive(_ response: URLResponse) { }
    func didReceive(_ data: Data) { }
    func didFinish() { }
    func didFailWithError(_ error: Error) { }
}

@MainActor private final class MangaSchemeReceiverFixture: NSObject, WKURLSchemeHandler, WKScriptMessageHandler,
                                                           WKNavigationDelegate, WKUIDelegate, UIScrollViewDelegate {
    private(set) var starts = 0
    private(set) var stops = 0
    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) { starts += 1 }
    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) { stops += 1 }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) { }
}

private actor MangaOpenRefreshGate {
    private var paused = false
    private var used = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func pauseOnce() async {
        guard !used else { return }; used = true; paused = true
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            for waiter in waiters { waiter.resume() }; waiters = []
        }
    }
    func waitUntilPaused() async {
        if paused { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor MangaOpenKV: HttpSyncKvTransport {
    private let bookId: String
    private let gate: MangaOpenRefreshGate
    private var paused = false
    private var bodies: [String: Data]
    private var contentTypes: [String: String] = [:]
    private var writes: [String] = []
    init(bookId: String, bookmark: HttpSyncBookmarkBlob, gate: MangaOpenRefreshGate) throws {
        self.bookId = bookId; self.gate = gate
        let entry = HttpSyncBookmarkMapEntry(etag: "remote-position", lastModified: bookmark.lastModified, value: bookmark)
        bodies = [httpSyncBooksMapKey: Data("{}".utf8),
                  httpSyncBookmarksMapPrefix + "remote.json": try JSONEncoder().encode([bookId: entry])]
    }
    func uploadedPage() throws -> Int? {
        // The manager also polls statistics/usage lanes. Their JSON or gzip PUT can finish
        // after the bookmark map; assert the actual bookmark upload, irrespective of order.
        guard let key = writes.last(where: { $0 == httpSyncBookmarksMapKey || $0.hasPrefix(httpSyncBookmarksMapPrefix) }),
              let body = bodies[key] else { return nil }
        return try JSONDecoder().decode([String: HttpSyncBookmarkMapEntry].self, from: body)[bookId]?.value?.chapterIndex
    }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        if !paused { paused = true; await gate.pauseOnce() }
        return bodies[key].map { .init(body: $0, contentType: contentTypes[key] ?? "application/json", lastModified: "", etag: "etag-\(key)") }
    }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        bodies[key] = body; contentTypes[key] = contentType; writes.append(key)
        return .init(key: key, lastModified: "2026-11-09T00:00:00Z", etag: "write-\(writes.count)", size: body.count)
    }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse {
        try await put(key: key, contentType: contentType, body: Data(contentsOf: fileURL))
    }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? { nil }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList {
        .init(keys: bodies.map { .init(key: $0.key, lastModified: "", etag: "etag-\($0.key)", size: $0.value.count) })
    }
    func delete(key: String) async throws { bodies[key] = nil; contentTypes[key] = nil }
}

private actor MissingCoverKV: HttpSyncKvTransport {
    var gets = 0
    func get(key: String) async throws -> HttpSyncKvFetched? { gets += 1; return nil }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse { throw URLError(.unsupportedURL) }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse { throw URLError(.unsupportedURL) }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? { nil }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList { .init(keys: []) }
    func delete(key: String) async throws { }
}

#if targetEnvironment(simulator)
/// Render the real views at point sizes that need not match the simulator's glass.
/// This catches regressions in narrow split views and large resizable windows.
nonisolated final class SeiunAppearanceTests: XCTestCase {
    @MainActor func testControlContrastInBothSchemes() throws {
        func luminance(_ color: UIColor, traits: UITraitCollection) throws -> Double {
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let values = try XCTUnwrap(color.resolvedColor(with: traits).cgColor
                .converted(to: space, intent: .defaultIntent, options: nil)?.components)
            let linear = values.map { value -> Double in
                let v = Double(value)
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let tint = try luminance(.seiunAccent, traits: traits)
            for color in [UIColor(Color.seiunOnAccent), .systemBackground, .secondarySystemGroupedBackground] {
                let surface = try luminance(color, traits: traits)
                XCTAssertGreaterThanOrEqual((max(tint, surface) + 0.05) / (min(tint, surface) + 0.05), 4.5)
            }
        }
    }

    @MainActor func testSettingsAndWelcomeAtResizableWindowSizes() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKeyAndVisible() }

        let config = UserConfig()
        let setup = FirstLaunchSetup()
        let pages: [(String, AnyView)] = [
            ("Welcome", AnyView(FirstLaunchSetupView(setup: setup) { _ in })),
            ("About", AnyView(NavigationStack { AboutView() })),
            ("Advanced", AnyView(NavigationStack { AdvancedView() })),
            ("Manga", AnyView(NavigationStack { MangaReaderSettingsView() })),
            ("EPUB", AnyView(NavigationStack { AppearanceView(userConfig: config, showDismiss: false) })),
            ("Popup", AnyView(NavigationStack { PopupCardsView(userConfig: config) }))
        ]
        let sizes = [CGSize(width: 320, height: 640), CGSize(width: 1024, height: 800),
                     CGSize(width: 2560, height: 1440)]
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        for (name, page) in pages {
            let host = UIHostingController(rootView: page.environment(config))
            container.addChild(host)
            container.view.addSubview(host.view)
            host.didMove(toParent: container)
            defer {
                host.willMove(toParent: nil)
                host.view.removeFromSuperview()
                host.removeFromParent()
            }
            for size in sizes {
                let narrow = size.width < 600
                host.traitOverrides.horizontalSizeClass = narrow ? .compact : .regular
                host.traitOverrides.preferredContentSizeCategory = narrow ? .accessibilityMedium : .large
                host.overrideUserInterfaceStyle = size.width > 1200 ? .dark : .light
                let bounds = CGRect(origin: .zero, size: size)
                host.view.frame = bounds
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(350))
                let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
                    host.view.drawHierarchy(in: bounds, afterScreenUpdates: true)
                }
                let attachment = XCTAttachment(image: image)
                attachment.name = "\(name)-\(Int(size.width))"
                attachment.lifetime = .keepAlways
                add(attachment)

                func checkScrollBounds(_ view: UIView) -> Int {
                    if view.isHidden || view.alpha == 0 { return 0 }
                    if let scroll = view as? UIScrollView, scroll.bounds.width > min(300, size.width * 0.4) {
                        if name != "Welcome" {
                            XCTAssertLessThanOrEqual(scroll.bounds.width, 840, "Keep settings in a readable column")
                        }
                        // The actual-size preview pans on both axes. Still inspect the controls below it.
                        if name == "Popup", scroll.accessibilityIdentifier == "card-preview" { return 0 }
                        XCTAssertLessThanOrEqual(scroll.contentSize.width, scroll.bounds.width + 1,
                                                 "\(name) overflows at \(size)")
                        return 1
                    }
                    return view.subviews.reduce(0) { $0 + checkScrollBounds($1) }
                }
                XCTAssertGreaterThan(checkScrollBounds(host.view), 0, "\(name) missing at \(size)")
            }
        }
    }
}
#endif

#if DEBUG
import AVFoundation

nonisolated final class BugReportVideoTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testPortraitExportPreservesSoundAndOrientationWithoutOriginalMetadata() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        // Generate an export-only clip with sound and add a private title and camera rotation.
        let asset = AVURLAsset(url: try await VideoPlaybackTests.exportMovie(in: root))
        let composition = AVMutableComposition()
        for kind in [AVMediaType.video, .audio] {
            let tracks = try await asset.loadTracks(withMediaType: kind)
            let input = try XCTUnwrap(tracks.first)
            let output = try XCTUnwrap(composition.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid))
            try output.insertTimeRange(try await input.load(.timeRange), of: input, at: .zero)
            if kind == .video {
                output.preferredTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 144, ty: 0)
            }
        }
        let title = AVMutableMetadataItem()
        title.identifier = .quickTimeMetadataTitle
        title.value = "Synthetic private recording" as NSString
        let source = root.appendingPathComponent("portrait.mov")
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        exporter.metadata = [title]
        try await exporter.export(to: source, as: .mov)
        let before = try await AVURLAsset(url: source).load(.commonMetadata)
        XCTAssertTrue(before.contains { $0.commonKey == .commonKeyTitle })

        let clip = try await BugReportVideo.prepare(source, maximumBytes: 10 * 1_048_576)
        defer { withExtendedLifetime(clip) {} }
        XCTAssertEqual(clip.url.pathExtension, "mp4")
        XCTAssertEqual(clip.duration, 12, accuracy: 0.1)
        XCTAssertEqual(clip.byteCount, try clip.url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let result = AVURLAsset(url: clip.url)
        let metadata = try await result.load(.commonMetadata)
        XCTAssertFalse(metadata.contains { $0.commonKey == .commonKeyTitle })
        let sound = try await result.loadTracks(withMediaType: .audio)
        XCTAssertEqual(sound.count, 1)
        let pictures = try await result.loadTracks(withMediaType: .video)
        let picture = try XCTUnwrap(pictures.first)
        let transformed = try await picture.load(.naturalSize).applying(picture.load(.preferredTransform))
        XCTAssertGreaterThan(abs(transformed.height), abs(transformed.width))
    }

    func testSilentClipIsDownsizedAndOnlyExportIsRemovedWhenDiscarded() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("large.mp4")
        try await VideoTestClip.write(to: source, seconds: 2, width: 1920, height: 1080, framesPerSecond: 6)
        var draft: BugReportVideo? = try await BugReportVideo.prepare(source, maximumBytes: 10 * 1_048_576)
        let url = try XCTUnwrap(draft?.url)
        let result = AVURLAsset(url: url)
        let tracks = try await result.loadTracks(withMediaType: .video)
        let size = try await XCTUnwrap(tracks.first).load(.naturalSize)
        XCTAssertLessThanOrEqual(size.width, 1280)
        XCTAssertLessThanOrEqual(size.height, 720)
        let sound = try await result.loadTracks(withMediaType: .audio)
        XCTAssertTrue(sound.isEmpty)
        let seconds = try await result.load(.duration).seconds
        XCTAssertEqual(seconds, 2, accuracy: 0.1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        draft = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testInvalidOversizedAndCancelledSelectionsNeverLeaveAnAttachment() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        func exports() throws -> Set<String> {
            let temp = FileManager.default.temporaryDirectory
            return Set(try FileManager.default.contentsOfDirectory(atPath: temp.path).filter { $0.hasPrefix("seiun-report-") })
        }
        let initial = try exports()
        let invalid = root.appendingPathComponent("broken.mov")
        try Data("not a video".utf8).write(to: invalid)
        do {
            _ = try await BugReportVideo.prepare(invalid, maximumBytes: 10 * 1_048_576)
            XCTFail("Invalid video accepted")
        } catch let failure as BugReportVideo.Failure { XCTAssertEqual(failure, .unreadable) }
        let source = root.appendingPathComponent("clip.mp4")
        try await VideoTestClip.write(to: source, seconds: 2, framesPerSecond: 6)
        do {
            _ = try await BugReportVideo.prepare(source, maximumBytes: 1024)
            XCTFail("Oversized video accepted")
        } catch is BugReportVideo.Failure {}
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await BugReportVideo.prepare(source, maximumBytes: 10 * 1_048_576)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled export accepted")
        } catch is CancellationError {}
        XCTAssertEqual(try exports(), initial)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
}
#endif
