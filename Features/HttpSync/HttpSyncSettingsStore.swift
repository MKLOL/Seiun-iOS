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

    nonisolated static let defaultBaseURL = HttpSyncConfig.hostedBaseURL

    private enum Keys {
        static let baseURL = "httpSync.baseURL"
        static let legacyRetired = "httpSync.privateLibrary.legacyRetired"
        static let syncMode = "httpSync.syncMode"
        static let lastSyncedAt = "httpSync.lastSyncedAt"
    }

    private let defaults: UserDefaults
    /// Keychain-backed computed properties do not automatically participate in Observation.
    /// Bumping this after a successful sign-in makes `isConfigured` and the Sync button refresh in
    /// the same UI transaction.
    private var tokenRevision = 0
    private var connectionGeneration: UInt64 = 0
    private(set) var username: String?
    @ObservationIgnored private var pendingIdentity: HttpSyncConfig?

    // Debug integration tests exercise the real transport against an isolated fixture server.
    #if DEBUG
    var baseURL = defaultBaseURL {
        didSet {
            guard Self.normalizeBaseURL(oldValue) != Self.normalizeBaseURL(baseURL) else { return }
            cachedToken = nil
            username = nil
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
            let previous = currentConfig()
            let changed = previous.token != trimmed
            if Keychain.set(trimmed.isEmpty ? nil : trimmed, for: credentialKey) {
                keychainLocked = false
                defaults.set(!trimmed.isEmpty, forKey: connectedKey)
                cachedToken = trimmed
                tokenRevision &+= 1
                if changed {
                    username = nil
                    if previous.isConfigured { Keychain.set(nil, for: usernameKey(previous)) }
                    connectionGeneration &+= 1
                    lastSyncedAt = nil
                    if self === Self.shared { SupportLog.shared.resetForAccountChange() }
                    BookSyncMediaStatistics.disconnect(defaults)
                }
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

    /// A login returns the same library token that all sync transports and local scopes already use.
    func signIn(username input: String, password: String,
                authenticate: (String, String, String) async throws -> BookSyncSignIn.Session = { base, name, password in
                    try await BookSyncSignIn.login(baseURL: base, username: name, password: password)
                }) async throws {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !password.isEmpty else { throw HttpSyncError("Enter your username and password.") }
        let generation = connectionGeneration
        let session = try await authenticate(baseURL, name, password)
        guard session.username == name, Self.validUsername(session.username), BookSyncSignIn.validToken(session.token) else {
            throw HttpSyncError("Book Sync returned an invalid account.")
        }
        try activate(session.token, generation: generation)
        saveUsername(session.username, for: currentConfig())
    }

    private static func validUsername(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private func usernameKey(_ config: HttpSyncConfig) -> String {
        credentialKey + ".username." + config.account
    }

    private func saveUsername(_ name: String, for config: HttpSyncConfig) {
        // If protected storage is unavailable, retry on next launch. Never revoke a working login.
        Keychain.set(name, for: usernameKey(config))
        username = name
    }

    /// Older installs already have everything needed to sync. Resolve only the display name,
    /// once per credential, without touching the connection, cursors or other account state.
    func restoreUsername(lookup: (HttpSyncConfig) async throws -> String = { config in
        try await BookSyncSignIn.username(for: config)
    }) async {
        guard username == nil else { return }
        let config = currentConfig()
        guard config.isConfigured, pendingIdentity != config else { return }
        if let saved = Keychain.get(usernameKey(config)), Self.validUsername(saved) {
            username = saved
            return
        }
        pendingIdentity = config
        defer { if pendingIdentity == config { pendingIdentity = nil } }
        guard let name = try? await lookup(config), !Task.isCancelled, currentConfig() == config,
              username == nil, Self.validUsername(name) else { return }
        saveUsername(name, for: config)
    }

    /// Legacy migration can still verify an existing token directly.
    func connect(_ input: String, verify: (HttpSyncConfig) async throws -> Void = { config in
        _ = try await PodcastAPI().access(config: config)
    }) async throws {
        let candidate = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { throw HttpSyncError("Enter a library token.") }
        let generation = connectionGeneration
        try await verify(HttpSyncConfig(baseURL: baseURL, token: candidate))
        try activate(candidate, generation: generation)
    }

    private func activate(_ candidate: String, generation: UInt64) throws {
        try Task.checkCancellation()
        guard generation == connectionGeneration else { throw CancellationError() }
        let replacing = isConfigured && token != candidate
        token = candidate
        guard token == candidate else { throw HttpSyncError("Could not save the token in the Keychain.") }
        if replacing, self === Self.shared { HttpUsageLane.shared.disconnect() }
        defaults.set(true, forKey: Keys.legacyRetired)
    }

    func disconnect() throws {
        let generation = connectionGeneration
        token = ""
        guard token.isEmpty else { throw HttpSyncError("Could not remove the token from the Keychain.") }
        // Also invalidate a still-verifying first connection that has no saved token yet.
        if generation == connectionGeneration { connectionGeneration &+= 1 }
        if self === Self.shared { HttpUsageLane.shared.disconnect() }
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
              url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              host == "seiun.moe" || host == "dragos.games",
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
        HttpSyncConfig.normalizeBaseURL(raw)
    }

    nonisolated static func isSecureBaseURL(_ raw: String) -> Bool {
        HttpSyncConfig.isSecureBaseURL(raw)
    }

    nonisolated static func isLocalHost(_ raw: String) -> Bool {
        HttpSyncConfig.isLocalHost(raw)
    }
}
