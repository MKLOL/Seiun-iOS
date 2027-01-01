// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Observation

/// Keep the same report format for installed servers. Only the previewed log block may be appended.
nonisolated struct BookSyncBugReport: Encodable, Sendable {
    let platform = "ios"
    let area: String
    let version: String
    let device: String
    let description: String
    private let hasMessage: Bool
    private let logsNeedSpace: Bool
    // JSONEncoder encodes Data as one base64 string and omits an absent image.
    let screenshotBase64: Data?

    let video: BugReportVideo?
    // Only the reviewed fields are in JSON. Video data travels as a separate file part.
    private enum CodingKeys: CodingKey {
        case platform, area, version, device, description, screenshotBase64
    }

    @MainActor init(draft: BugReportDraft, attachment: BugReportImage?, video: BugReportVideo? = nil) {
        self.video = video
        area = draft.area.rawValue
        version = draft.version
        device = draft.device
        let message = draft.message
        hasMessage = !message.isEmpty
        logsNeedSpace = draft.logsNeedSpace
        if let log = draft.bookSyncLog {
            description = message.isEmpty ? log : message + "\n\n" + log
        } else {
            description = message
        }
        screenshotBase64 = attachment?.jpeg
    }

    var validationError: Failure? {
        guard video == nil || screenshotBase64 == nil else { return .invalid }
        if let video, !(1...Self.adminVideoLimit).contains(video.byteCount) { return .videoTooLarge }
        guard hasMessage || screenshotBase64 != nil || video != nil else { return .empty }
        guard description.unicodeScalars.count <= 4_000 else { return .tooLong }
        guard !logsNeedSpace else { return .noLogSpace }
        if let screenshotBase64, !(1...BugReportImage.maximumBytes).contains(screenshotBase64.count) {
            return .tooLarge
        }
        guard (1...64).contains(area.unicodeScalars.count), (1...80).contains(version.unicodeScalars.count),
              (1...128).contains(device.unicodeScalars.count) else { return .invalid }
        return nil
    }

    enum Failure: Error, Equatable {
        case empty, tooLong, noLogSpace, tooLarge, videoTooLarge, videoUnavailable, invalid, connection, conflict, busy, full, unconfirmed

        var message: String {
            switch self {
            case .empty: "Add a description, screenshot or video."
            case .tooLong: "Shorten the description to 4,000 characters or fewer to use Book Sync."
            case .noLogSpace: "Shorten your description to leave room for logs, uncheck Attach logs, or use email."
            case .tooLarge: "Choose a smaller screenshot or remove it and try again."
            case .videoTooLarge: "That video exceeds your Book Sync limit. Trim it in Photos and try again."
            case .videoUnavailable: "This server couldn’t accept a video. You can share the report or remove the video and send just the text."
            case .invalid: "Book Sync couldn’t accept this report. Check your description and attachment, or use email."
            case .connection: "Check your Book Sync connection and try again, or use email below."
            case .conflict: "That report ID is taken. Retry to send with a new ID."
            case .busy: "Too many reports. Wait a while before trying again."
            case .full: "The report inbox is full. Try later or use email below."
            case .unconfirmed: "Couldn’t confirm delivery. Check your connection and retry to confirm this report."
            }
        }
    }

    static func canSend(using config: HttpSyncConfig) -> Bool {
        config.baseURL == HttpSyncSettingsStore.defaultBaseURL && !config.token.isEmpty &&
            config.token.utf8.allSatisfy { (33...126).contains($0) }
    }

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    typealias FileTransport = @Sendable (URLRequest, URL) async throws -> (Data, URLResponse)
    static let regularVideoLimit = 10 * 1024 * 1024
    static let adminVideoLimit = 40 * 1024 * 1024

    /// Older servers and offline devices default to the smaller limit. Only the
    /// service can grant the larger allowance. No media is sent by this query.
    static func videoLimit(config: HttpSyncConfig, transport: Transport = upload) async -> Int {
        struct Limits: Decodable { let maxVideoBytes: Int }
        guard canSend(using: config),
              let url = URL(string: HttpSyncSettingsStore.defaultBaseURL + "/v1/bug-reports/limits")
        else { return regularVideoLimit }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await transport(request),
              let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
              let limits = try? JSONDecoder().decode(Limits.self, from: data),
              limits.maxVideoBytes == adminVideoLimit else { return regularVideoLimit }
        return adminVideoLimit
    }

    private struct Receipt: Decodable { let id: String }

    @concurrent func send(id: String, config: HttpSyncConfig, fileTransport: FileTransport = uploadFile,
                          transport: Transport) async throws {
        if let validationError { throw validationError }
        guard Self.canSend(using: config) else { throw Failure.connection }
        guard id.utf8.count == 16, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let url = URL(string: HttpSyncSettingsStore.defaultBaseURL + "/v1/bug-reports/" + id)
        else { throw Failure.invalid }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let json = try encoder.encode(self)
        try Task.checkCancellation()
        let (body, response): (Data, URLResponse)
        if let video {
            let boundary = "Seiun-" + UUID().uuidString
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            try Self.writeMultipart(to: file, boundary: boundary, json: json, video: video)
            try Task.checkCancellation()
            (body, response) = try await fileTransport(request, file)
        } else {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = json
            (body, response) = try await transport(request)
        }
        guard let http = response as? HTTPURLResponse, http.url == url else { throw Failure.unconfirmed }
        switch http.statusCode {
        case 200, 201:
            guard (try? JSONDecoder().decode(Receipt.self, from: body))?.id == id else { throw Failure.unconfirmed }
        case 400, 422: throw video == nil ? Failure.invalid : Failure.videoUnavailable
        case 404, 405, 415, 503: throw video == nil ? Failure.unconfirmed : Failure.videoUnavailable
        case 401, 403: throw Failure.connection
        case 409: throw Failure.conflict
        case 413: throw video == nil ? Failure.tooLarge : Failure.videoTooLarge
        case 429: throw Failure.busy
        case 507: throw Failure.full
        default: throw Failure.unconfirmed
        }
    }

    // Stream a bounded temporary multipart body to disk. URLSession can then
    // upload from the file without keeping multiple copies of the video in RAM.
    private static func writeMultipart(to file: URL, boundary: String, json: Data, video: BugReportVideo) throws {
        var header = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"report\"\r\nContent-Type: application/json; charset=utf-8\r\n\r\n".utf8)
        header.append(json)
        header.append(Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"video\"; filename=\"report.mp4\"\r\nContent-Type: video/mp4\r\n\r\n".utf8))
        try header.write(to: file, options: [.withoutOverwriting, .completeFileProtection])
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        try output.seekToEnd()
        let input = try FileHandle(forReadingFrom: video.url)
        defer { try? input.close() }
        var remaining = video.byteCount
        while let block = try input.read(upToCount: 256 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            remaining -= block.count
            guard remaining >= 0 else { throw Failure.invalid }
            try output.write(contentsOf: block)
        }
        guard remaining == 0 else { throw Failure.invalid }
        try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }

    static func upload(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let session = privateSession()
        defer { session.invalidateAndCancel() }
        return try await session.data(for: request)
    }

    private static func uploadFile(_ request: URLRequest, file: URL) async throws -> (Data, URLResponse) {
        let session = privateSession(video: true)
        defer { session.invalidateAndCancel() }
        return try await session.upload(for: request, fromFile: file)
    }

    private static func privateSession(video: Bool = false) -> URLSession {
        let options = URLSessionConfiguration.ephemeral
        options.httpCookieStorage = nil
        options.httpShouldSetCookies = false
        options.urlCredentialStorage = nil
        options.urlCache = nil
        options.timeoutIntervalForRequest = 20
        options.timeoutIntervalForResource = video ? 300 : 45
        // The sync delegate rejects every redirect, including same-host redirects.
        return URLSession(configuration: options, delegate: PrivateLibraryRequestDelegate(), delegateQueue: nil)
    }
}

/// One in-memory attempt per draft. An interrupted PUT can be repeated with
/// the same ID, including when the server saved it but the reply was lost.
@MainActor @Observable
final class BookSyncBugDelivery {
    private(set) var sending = false
    private(set) var receipt: String?
    private(set) var failure: BookSyncBugReport.Failure?
    private var id: String?

    func edited() {
        guard !sending else { return }
        id = nil
        receipt = nil
        failure = nil
    }

    func submit(_ report: BookSyncBugReport, config: HttpSyncConfig,
                transport: BookSyncBugReport.Transport = BookSyncBugReport.upload) async {
        guard !sending, receipt == nil else { return }
        let requestID = id ?? String(format: "%016llx", UInt64.random(in: .min ... .max))
        id = requestID
        failure = nil
        sending = true
        defer { sending = false }
        do {
            try await report.send(id: requestID, config: config, transport: transport)
            receipt = requestID
        } catch let problem as BookSyncBugReport.Failure {
            if problem == .conflict { id = nil }
            failure = problem
        } catch {
            failure = .unconfirmed
        }
    }
}
