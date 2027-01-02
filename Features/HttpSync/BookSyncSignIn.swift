// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import CryptoKit
import CommonCrypto

/// Only a derived credential goes to /login. The rest of the app keeps using its existing bearer credential.
nonisolated enum BookSyncSignIn {
    struct LoginReply: Decodable, Sendable {
        let username: String
        let token: String?
        let useToken: Bool?
    }

    struct Session: Sendable {
        let username: String
        let token: String
    }

    private struct Identity: Decodable { let username: String }

    // In particular, a 307/308 must never forward a password to another destination.
    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let transport: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }()

    private static func request(_ baseURL: String, path: String) throws -> URLRequest {
        let base = HttpSyncConfig.normalizeBaseURL(baseURL)
        var allowed = base == HttpSyncConfig.hostedBaseURL
        #if DEBUG
        // The UI test server can only listen on loopback. This branch is absent in release builds.
        if ProcessInfo.processInfo.environment["HOSHI_UI_TESTING"] == "1",
           let parts = URLComponents(string: base), parts.scheme == "http", parts.host == "127.0.0.1",
           HttpSyncConfig.isSecureBaseURL(base) { allowed = true }
        #endif
        guard allowed, let url = URL(string: base + path) else {
            throw HttpSyncError("Check the Book Sync server address.")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    static func loginRequest(baseURL: String, username: String, password: String) throws -> URLRequest {
        var request = try request(baseURL, path: "/v1/login")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let name = username.lowercased()
        // Some legacy tokens are stored only as SHA-256 digests. The server can recognize
        // one without receiving the typed password or its fast, unsalted hash.
        let digest = SHA256.hash(data: Data(password.utf8)).map { String(format: "%02x", $0) }.joined()
        request.httpBody = try JSONEncoder().encode([
            "username": username,
            "password": derive(password, salt: name),
            "tokenProof": derive(digest, salt: "book-sync-token:" + name)
        ])
        return request
    }

    private static func derive(_ password: String, salt name: String) throws -> String {
        // Match the website's existing credential format for both passwords and library tokens.
        // Count UTF-8 bytes explicitly so non-ASCII characters and embedded NULs survive.
        let salt = Array(name.utf8)
        var key = [UInt8](repeating: 0, count: 32)
        let status = password.withCString { bytes in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), bytes, password.utf8.count,
                                  salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                  100_000, &key, 32)
        }
        guard status == kCCSuccess else { throw HttpSyncError("Unable to prepare the Book Sync sign-in.") }
        return Data(key).base64EncodedString()
    }

    static func identityRequest(_ config: HttpSyncConfig) throws -> URLRequest {
        guard config.isConfigured else { throw HttpSyncError("Connect to Book Sync first.") }
        var request = try request(config.baseURL, path: "/v1/me")
        request.setValue("Bearer " + config.token, forHTTPHeaderField: "Authorization")
        return request
    }

    @concurrent static func login(baseURL: String, username: String, password: String) async throws -> Session {
        let request = try loginRequest(baseURL: baseURL, username: username, password: password)
        try Task.checkCancellation()
        let reply: LoginReply = try await send(request)
        return try await resolve(reply, baseURL: baseURL, username: username, input: password)
    }

    static func validToken(_ value: String) -> Bool {
        // Existing custom credentials and the server's reader.<id> aliases.
        value.utf8.count <= 128 && value.wholeMatch(of: /[A-Za-z0-9_-]+(?:[.][A-Za-z0-9_-]+)?/) != nil
    }

    static func resolve(_ reply: LoginReply, baseURL: String, username: String, input: String,
                        lookup: @Sendable (HttpSyncConfig) async throws -> String = { config in
                            try await BookSyncSignIn.username(for: config)
                        }) async throws -> Session {
        let invalid = HttpSyncError("Book Sync returned an invalid account.")
        guard reply.username == username else { throw invalid }
        if reply.useToken == true {
            // Only a successful token proof permits sending the original token as a bearer.
            guard reply.token == nil, validToken(input) else { throw invalid }
            try Task.checkCancellation()
            let owner = try await lookup(HttpSyncConfig(baseURL: baseURL, token: input))
            guard owner == reply.username else { throw invalid }
            return Session(username: owner, token: input)
        }
        guard let token = reply.token else { throw invalid }
        return Session(username: reply.username, token: token)
    }

    static func username(for config: HttpSyncConfig) async throws -> String {
        let result: Identity = try await send(identityRequest(config))
        return result.username
    }

    private static func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (bytes, response) = try await transport.bytes(for: request)
        defer { bytes.task.cancel() }
        let invalid = HttpSyncError("Book Sync returned an unexpected response. Try again later.")
        guard let http = response as? HTTPURLResponse else { throw invalid }
        // Never display an authentication endpoint's response body or log the request.
        switch http.statusCode {
        case 200: break
        case 403: throw HttpSyncError("For two-factor authentication, enter your library token in the Password field.")
        case 400, 401: throw HttpSyncError("Check your username and password or library token.")
        case 429: throw HttpSyncError("Too many attempts. Wait a few minutes and try again.")
        default: throw invalid
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 8192 else { throw invalid }
            data.append(byte)
        }
        guard let value = try? JSONDecoder().decode(T.self, from: data) else { throw invalid }
        return value
    }
}
