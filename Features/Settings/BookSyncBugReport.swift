// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Observation

/// Keep the wire format separate from email templates, account details and diagnostics.
nonisolated struct BookSyncBugReport: Encodable, Sendable {
    let platform = "ios"
    let area: String
    let version: String
    let device: String
    let description: String
    // JSONEncoder encodes Data as one base64 string and omits an absent image.
    let screenshotBase64: Data?

    @MainActor init(draft: BugReportDraft, attachment: BugReportImage?) {
        area = draft.area.rawValue
        version = draft.version
        device = draft.device
        description = draft.description.trimmingCharacters(in: .whitespacesAndNewlines)
        screenshotBase64 = attachment?.jpeg
    }

    var validationError: Failure? {
        guard !description.isEmpty || screenshotBase64 != nil else { return .empty }
        guard description.unicodeScalars.count <= 4_000 else { return .tooLong }
        if let screenshotBase64, !(1...BugReportImage.maximumBytes).contains(screenshotBase64.count) {
            return .tooLarge
        }
        guard (1...64).contains(area.unicodeScalars.count), (1...80).contains(version.unicodeScalars.count),
              (1...128).contains(device.unicodeScalars.count) else { return .invalid }
        return nil
    }

    enum Failure: Error, Equatable {
        case empty, tooLong, tooLarge, invalid, connection, conflict, busy, full, unconfirmed

        var message: String {
            switch self {
            case .empty: "Add a description or a screenshot."
            case .tooLong: "Shorten the description to 4,000 characters or fewer to use Book Sync."
            case .tooLarge: "Choose a smaller screenshot or remove it and try again."
            case .invalid: "Book Sync couldn’t accept this report. Check your description and screenshot, or use email."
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
    private struct Receipt: Decodable { let id: String }

    @concurrent func send(id: String, config: HttpSyncConfig, transport: Transport) async throws {
        if let validationError { throw validationError }
        guard Self.canSend(using: config) else { throw Failure.connection }
        guard id.utf8.count == 16, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let url = URL(string: HttpSyncSettingsStore.defaultBaseURL + "/v1/bug-reports/" + id)
        else { throw Failure.invalid }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        request.httpBody = try encoder.encode(self)
        try Task.checkCancellation()
        let (body, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse, http.url == url else { throw Failure.unconfirmed }
        switch http.statusCode {
        case 200, 201:
            guard (try? JSONDecoder().decode(Receipt.self, from: body))?.id == id else { throw Failure.unconfirmed }
        case 400, 422: throw Failure.invalid
        case 401, 403: throw Failure.connection
        case 409: throw Failure.conflict
        case 413: throw Failure.tooLarge
        case 429: throw Failure.busy
        case 507: throw Failure.full
        default: throw Failure.unconfirmed
        }
    }

    static func upload(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let options = URLSessionConfiguration.ephemeral
        options.httpCookieStorage = nil
        options.httpShouldSetCookies = false
        options.urlCredentialStorage = nil
        options.urlCache = nil
        options.timeoutIntervalForRequest = 20
        options.timeoutIntervalForResource = 45
        // The sync delegate rejects every redirect, including same-host redirects.
        let session = URLSession(configuration: options, delegate: PrivateLibraryRequestDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await session.data(for: request)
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
