//
//  HttpSyncSettingsStore.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Private library credentials are bound to the hosted service and stored in the Keychain.
//

import Foundation

/// How "Sync now" / auto hooks behave. Kept as a stored enum so the UI can offer a toggle and the
/// orchestrator can extend behavior later without touching the wire format.
enum HttpSyncMode: String, CaseIterable, Codable, Sendable {
    /// Reconcile only when the user taps "Sync now" (auto push hooks still fire if enabled).
    case manual
    /// Reserved for a future on-resume / periodic auto-reconcile path.
    case automatic
}

@Observable
final class HttpSyncSettingsStore {
    @MainActor static let shared = HttpSyncSettingsStore()

    nonisolated static let defaultBaseURL = "https://dragos.games/api/book_sync"

    private enum Keys {
        static let baseURL = "httpSync.baseURL"
        static let legacyRetired = "httpSync.privateLibrary.legacyRetired"
        static let syncMode = "httpSync.syncMode"
        static let lastSyncedAt = "httpSync.lastSyncedAt"
    }

    private let defaults: UserDefaults
    /// Keychain-backed computed properties do not automatically participate in Observation.
    /// Bumping this after a successful paste makes `isConfigured` and the Sync button refresh in
    /// the same UI transaction.
    private var tokenRevision = 0
    private var connectionGeneration: UInt64 = 0

    // Debug integration tests exercise the real transport against an isolated fixture server.
    #if DEBUG
    var baseURL = defaultBaseURL {
        didSet {
            guard Self.normalizeBaseURL(oldValue) != Self.normalizeBaseURL(baseURL) else { return }
            cachedToken = nil
            connectionGeneration &+= 1
            lastSyncedAt = nil
        }
    }
    #else
    let baseURL = defaultBaseURL
    #endif

    private var credentialKey: String {
        #if DEBUG
        if Self.normalizeBaseURL(baseURL) != Self.defaultBaseURL {
            return SecretKeys.hostedLibraryToken + ".fixture." + PodcastRules.account(baseURL: baseURL, token: "")
        }
        #endif
        return SecretKeys.hostedLibraryToken
    }

    // Keychain items can outlive an installation. Only resume a library this installation
    // connected to. Build 14 and earlier recorded legacyRetired on every successful connection.
    private var connectedKey: String { "httpSync.connected." + credentialKey }

    /// Whether HTTP sync auto-push hooks are wired up. "Sync now" works regardless.
    var enabled: Bool { isConfigured }

    var syncMode: HttpSyncMode {
        didSet { defaults.set(syncMode.rawValue, forKey: Keys.syncMode) }
    }

    /// Highest `lastModified` (RFC 3339 UTC) the client has applied. Drives the inbound
    /// `?since=` filter so we never re-fetch unchanged keys. Managed by the reconciler, not the
    /// UI. `nil` until the first successful reconcile.
    var lastSyncedAt: String? {
        didSet {
            if let lastSyncedAt, !lastSyncedAt.isEmpty {
                defaults.set(lastSyncedAt, forKey: Keys.lastSyncedAt)
            } else {
                defaults.removeObject(forKey: Keys.lastSyncedAt)
            }
        }
    }

    /// The Keychain value, read once. Sync compares the account dozens of times per five-second
    /// poll, and each Keychain read blocks the main thread; only this store writes the token.
    @ObservationIgnored private var cachedToken: String?
    /// True when the last Keychain read failed (e.g., background wake before first unlock).
    @ObservationIgnored private var keychainLocked = false

    /// Whether the token cannot currently be read from the Keychain (e.g., device still locked
    /// after reboot). Callers must not cancel or discard background transfers while locked.
    var isKeychainLocked: Bool {
        _ = token
        return keychainLocked
    }

    /// Bearer token sent in the `Authorization` header. Stored in the Keychain, NOT UserDefaults.
    var token: String {
        get {
            _ = tokenRevision
            if let cachedToken { return cachedToken }
            do {
                let stored = try Keychain.read(credentialKey) ?? ""
                keychainLocked = false
                let connected = defaults.object(forKey: connectedKey) as? Bool ?? defaults.bool(forKey: Keys.legacyRetired)
                let active = connected ? stored : ""
                cachedToken = active
                return active
            } catch {
                // A background launch before the first unlock must not cache a signed-out state.
                keychainLocked = true
                return ""
            }
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let changed = token != trimmed
            if Keychain.set(trimmed.isEmpty ? nil : trimmed, for: credentialKey) {
                keychainLocked = false
                defaults.set(!trimmed.isEmpty, forKey: connectedKey)
                cachedToken = trimmed
                tokenRevision &+= 1
                if changed { connectionGeneration &+= 1; lastSyncedAt = nil }
            }
        }
    }

    /// True iff we have a secure base URL and a token — the precondition for any network call.
    var isConfigured: Bool {
        !baseURL.trimmingCharacters(in: .whitespaces).isEmpty &&
        !token.trimmingCharacters(in: .whitespaces).isEmpty &&
        Self.isSecureBaseURL(baseURL)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.syncMode = HttpSyncMode(rawValue: defaults.string(forKey: Keys.syncMode) ?? "") ?? .manual
        self.lastSyncedAt = defaults.string(forKey: Keys.lastSyncedAt)
    }

    /// New tokens enter the active account only after a read-only authenticated request.
    func connect(_ input: String, verify: (HttpSyncConfig) async throws -> Void = { config in
        _ = try await PodcastAPI().access(config: config)
    }) async throws {
        let candidate = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { throw HttpSyncError("Enter a library token.") }
        let generation = connectionGeneration
        try await verify(HttpSyncConfig(baseURL: baseURL, token: candidate))
        try Task.checkCancellation()
        guard generation == connectionGeneration else { throw CancellationError() }
        token = candidate
        guard token == candidate else { throw HttpSyncError("Could not save the token in the Keychain.") }
        defaults.set(true, forKey: Keys.legacyRetired)
    }

    func disconnect() throws {
        let generation = connectionGeneration
        token = ""
        guard token.isEmpty else { throw HttpSyncError("Could not remove the token from the Keychain.") }
        // Also invalidate a still-verifying first connection that has no saved token yet.
        if generation == connectionGeneration { connectionGeneration &+= 1 }
        defaults.set(true, forKey: Keys.legacyRetired)
    }

    /// Older versions used one Keychain slot for every server, even across reinstalls.
    /// A host-bound credential or matching previously synced catalogue identifies its origin.
    func restoreLegacyAccess() async {
        guard baseURL == Self.defaultBaseURL, !isConfigured, !defaults.bool(forKey: Keys.legacyRetired),
              let old = Keychain.get(SecretKeys.httpSyncToken), !old.isEmpty else { return }
        let oldHost = defaults.string(forKey: Keys.baseURL)
        let scope = PodcastRules.account(baseURL: Self.defaultBaseURL, token: old)
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let catalogue = root.appendingPathComponent("HoshiCloudCatalogue/\(scope)/catalogue.json")
        let podcasts = root.appendingPathComponent("Podcasts/\(scope)")
        let knownHostedAccount = FileManager.default.fileExists(atPath: podcasts.path) || FileManager.default.fileExists(atPath: catalogue.path)
        guard Self.canMigrateLegacyToken(savedURL: oldHost, hostedAccountEvidence: knownHostedAccount) else { return }
        do {
            try await connect(old)
        } catch let failure as PodcastHTTPError where failure.status == 401 {
            if !isConfigured { defaults.set(false, forKey: connectedKey) }
            defaults.set(true, forKey: Keys.legacyRetired)
        } catch {
            // Connectivity failures leave migration available on the next launch.
        }
    }

    nonisolated static func canMigrateLegacyToken(savedURL: String?, hostedAccountEvidence: Bool) -> Bool {
        guard let savedURL else { return hostedAccountEvidence }
        guard let url = URLComponents(string: normalizeBaseURL(savedURL)),
              url.scheme?.lowercased() == "https", url.host?.lowercased() == "dragos.games",
              url.port == nil || url.port == 443, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return false }
        return url.percentEncodedPath == "/api/book_sync"
    }

    /// A denial arriving after an account switch must never sign out the new session.
    func rejectIfUnauthorized(_ status: Int?, for request: HttpSyncConfig) {
        guard status == 401, currentConfig() == request else { return }
        try? disconnect()
    }

    /// Snapshot of the connection parameters for handing to a transport off the main actor.
    func currentConfig() -> HttpSyncConfig {
        HttpSyncConfig(baseURL: Self.normalizeBaseURL(baseURL), token: token, generation: connectionGeneration)
    }

    func recordCursor(_ cursor: String, for config: HttpSyncConfig) {
        if currentConfig() == config { lastSyncedAt = cursor }
    }

    nonisolated private static func normalizeBaseURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Permit explicit self-hosted LAN endpoints; public endpoints still require TLS.
    nonisolated static func isSecureBaseURL(_ raw: String) -> Bool {
        let normalized = normalizeBaseURL(raw)
        guard let components = URLComponents(string: normalized),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else { return false }
        if scheme == "https" { return true }
        if scheme == "http" {
            return isLocalHost(host)
        }
        return false
    }

    nonisolated static func isLocalHost(_ raw: String) -> Bool {
        let host = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host == "::1" || host.hasSuffix(".local") { return true }
        if host.contains(":"), host.hasPrefix("fc") || host.hasPrefix("fd") || host.hasPrefix("fe80:") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        return octets[0] == 10 || octets[0] == 127 ||
            (octets[0] == 192 && octets[1] == 168) ||
            (octets[0] == 172 && (16...31).contains(octets[1])) ||
            (octets[0] == 169 && octets[1] == 254)
    }
}

/// Sendable snapshot of the bits a transport needs, so the reconciler/manager can build a
/// `HttpSyncKvClient` without touching the `@MainActor` store off the main thread.
nonisolated struct HttpSyncConfig: Sendable, Equatable {
    let baseURL: String
    let token: String
    /// Distinguishes an old A operation from a new A after switching A → B → A.
    let generation: UInt64
    init(baseURL: String, token: String, generation: UInt64 = 0) {
        self.baseURL = baseURL; self.token = token; self.generation = generation
    }
    var isConfigured: Bool { !baseURL.isEmpty && !token.isEmpty && HttpSyncSettingsStore.isSecureBaseURL(baseURL) }
    /// Names the library in files on this device without storing its token.
    var account: String { PodcastRules.account(baseURL: baseURL, token: token) }
}
