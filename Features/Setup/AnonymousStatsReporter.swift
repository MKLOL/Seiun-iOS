import Foundation
import Observation
import UIKit

nonisolated enum HoshiAutomation {
    /// Explicitly opted-in acceptance runs must not resume a reader's real sync or open their shelf.
    static var isDeviceAcceptance: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["HOSHI_DEVICE_ACCEPTANCE"] == "1"
        #else
        false
        #endif
    }

    static var isTesting: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment.keys.contains { $0.hasPrefix("HOSHI_UI_TESTING") || $0.hasPrefix("XCTest") || $0 == "XCInjectBundleInto" }
            || NSClassFromString("XCTestCase") != nil
    }

    /// The launch environment as a UI-test fixture may read it. Fixtures replace real data: the
    /// sync account, reading history, reader preferences and books. They exist only on a
    /// simulator, so a Debug build on a real device ignores them and a test run pointed at it
    /// by mistake cannot overwrite a library.
    static var fixtureEnvironment: [String: String] {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.environment
        #else
        [:]
        #endif
    }

    #if DEBUG && targetEnvironment(simulator)
    static let statisticsFixtureRoot: URL? = {
        guard fixtureEnvironment["HOSHI_UI_TESTING_STATISTICS"] == "1" else { return nil }
        return FileManager.default.temporaryDirectory.appendingPathComponent("StatisticsUITestFixture", isDirectory: true)
    }()
    #endif

    static var preventReports: Bool {
        #if DEBUG || targetEnvironment(simulator)
        true
        #else
        isTesting
        #endif
    }
}

/// The complete wire whitelist. No titles, file names, device name, account, server URL,
/// sync identifiers or credentials can enter this payload.
nonisolated struct AnonymousStatsPayload: Encodable, Sendable {
    let installId: String
    var platform = "ios"
    var appVersion: String?
    var versionCode: Int?
    var buildType: String?
    var osVersion: String?
    var manufacturer: String?
    var model: String?
    var emulator: Bool?
    var screenWidthPx: Int?
    var screenHeightPx: Int?
    var locale: String?
    var appLanguage: String?
    var epubCount: Int?
    var mangaCount: Int?
    var cloudOnlyCount: Int?
    var dictionaryCount: Int?
    var httpSyncEnabled: Bool?
    var driveSyncEnabled: Bool?
    var readerContinuous: Bool?
    var readerVertical: Bool?
}

nonisolated struct AnonymousStatsState: Codable, Equatable, Sendable {
    // This opt-in is local only. It never enters the network payload.
    var consent: UUID?
    var installId: String?
    var notBefore: Date?
    var lastSentAt: Date?
    var lastAttemptAt: Date?
}

@Observable @MainActor
final class AnonymousStatsReporter {
    static let shared = AnonymousStatsReporter()
    static let sendInterval: TimeInterval = 20 * 60 * 60
    static let retryInterval: TimeInterval = 60 * 60
    enum Outcome: Equatable { case sent, rejected, failed, notDue, disabled, automatedRun }
    private(set) var enabled: Bool
    private let defaults: UserDefaults
    private let directory: URL
    private let now: () -> Date
    private let automated: () -> Bool
    private let collect: @MainActor (String) -> AnonymousStatsPayload
    private let post: (Data) async throws -> Int
    private var pending: Task<Void, Never>?
    private var sending = false
    private static let consentKey = "anonymousStats.consent.v1"

    init(defaults: UserDefaults = .standard, directory: URL? = nil,
         now: @escaping () -> Date = Date.init,
         automated: @escaping () -> Bool = { HoshiAutomation.preventReports },
         collect: @escaping @MainActor (String) -> AnonymousStatsPayload = AnonymousStatsReporter.collect,
         post: @escaping (Data) async throws -> Int = { try await AnonymousStatsTransport.post($0) }) {
        self.defaults = defaults
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AnonymousStats", isDirectory: true)
        self.now = now
        self.automated = automated
        self.collect = collect
        self.post = post
        self.enabled = false
        // Preferences can come back from an older installation. Require a matching
        // opt-in in the backup-excluded state directory before enabling reports.
        defaults.removeObject(forKey: "anonymousStats.enabled")
        if defaults.string(forKey: Self.consentKey) != nil, readState() != nil {
            self.enabled = true
        } else {
            // A disabled installation never schedules a report to clean up stale files.
            defaults.removeObject(forKey: Self.consentKey)
            try? FileManager.default.removeItem(at: self.directory.appendingPathComponent("state.json"))
        }
    }

    /// One delayed attempt per foreground transition; a pending attempt is shared by all scenes.
    func onForeground() {
        guard enabled, !automated(), pending == nil else { return }
        pending = Task { [weak self] in
            defer { self?.pending = nil }
            do { try await Task.sleep(for: .seconds(Double.random(in: 60...300))) }
            catch { return }
            _ = await self?.reportIfDue()
        }
    }

    func setEnabled(_ enabled: Bool) {
        if enabled {
            guard !self.enabled else { return }
            let consent = UUID()
            do {
                try writeState(.init(consent: consent, notBefore: now().addingTimeInterval(Self.sendInterval)))
                defaults.set(consent.uuidString, forKey: Self.consentKey)
                self.enabled = true
            } catch {
                defaults.removeObject(forKey: Self.consentKey)
            }
        } else {
            self.enabled = false
            defaults.removeObject(forKey: Self.consentKey)
            pending?.cancel()
            // A cancelled task's defer clears its own pending slot. Cancellation propagates
            // through URLSession.data, so opting out also cancels a request already in flight.
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func reportIfDue() async -> Outcome {
        guard !automated() else { return .automatedRun }
        guard enabled else { try? FileManager.default.removeItem(at: directory); return .disabled }
        guard !sending else { return .notDue }
        let at = now()
        do {
            guard var state = readState() else {
                setEnabled(false)
                return .disabled
            }
            // A clock set backward leaves these dates further ahead than any wait set here. The
            // wait then starts again from the corrected clock: the old date is never waited for,
            // and no report leaves sooner than the interval the privacy policy promises.
            if let date = state.notBefore, date > at {
                if date.timeIntervalSince(at) > Self.sendInterval {
                    state.notBefore = at.addingTimeInterval(Self.sendInterval)
                    try writeState(state)
                }
                return .notDue
            }
            if let date = state.lastSentAt {
                if date > at {
                    state.lastSentAt = at
                    try writeState(state)
                    return .notDue
                }
                if at.timeIntervalSince(date) < Self.sendInterval { return .notDue }
            }
            if let date = state.lastAttemptAt, (0..<Self.retryInterval).contains(at.timeIntervalSince(date)) { return .notDue }
            let id = state.installId ?? UUID().uuidString.lowercased()
            state.installId = id
            try writeState(state)
            let body = try JSONEncoder().encode(collect(id))
            guard enabled else { return .disabled }
            sending = true
            defer { sending = false }
            let status: Int?
            do { status = try await post(body) }
            catch is CancellationError { return enabled ? .failed : .disabled }
            catch { status = nil }
            guard enabled, readState()?.installId == id else { return .disabled }
            let handled = AnonymousStatsTransport.handled(status)
            if handled { state.notBefore = nil; state.lastSentAt = now(); state.lastAttemptAt = nil }
            else { state.lastAttemptAt = now() }
            try writeState(state)
            if let status, (200...299).contains(status) { return .sent }
            return handled ? .rejected : .failed
        } catch { return .failed }
    }

    func readState() -> AnonymousStatsState? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("state.json")),
              var state = try? JSONDecoder().decode(AnonymousStatsState.self, from: data),
              let consent = state.consent,
              consent.uuidString == defaults.string(forKey: Self.consentKey) else { return nil }
        if let id = state.installId {
            let characters = Array(id)
            if UUID(uuidString: id) == nil || id != id.lowercased() || characters.count != 36 || characters[14] != "4" || !"89ab".contains(characters[19]) {
                state.installId = nil
            }
        }
        return state
    }

    private func writeState(_ state: AnonymousStatsState) throws {
        var directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try directory.setResourceValues(resources)
        try JSONEncoder().encode(state).write(to: directory.appendingPathComponent("state.json"), options: .atomic)
    }

    private static func collect(_ id: String) -> AnonymousStatsPayload {
        var payload = AnonymousStatsPayload(installId: id)
        payload.appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        payload.versionCode = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init)
        payload.buildType = "release"
        payload.osVersion = UIDevice.current.systemVersion
        payload.manufacturer = "Apple"
        // Hardware family, never UIDevice.name or identifierForVendor.
        var system = utsname()
        if uname(&system) == 0 {
            payload.model = withUnsafePointer(to: &system.machine) {
                $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
            }
        }
        payload.emulator = false
        if let screen = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.screen {
            let size = screen.nativeBounds.size
            payload.screenWidthPx = Int(min(size.width, size.height))
            payload.screenHeightPx = Int(max(size.width, size.height))
        }
        payload.locale = Locale.current.language.languageCode?.identifier
        // The language alone: the stored preference also names a region, such as `en-RO`.
        payload.appLanguage = (UserDefaults.standard.array(forKey: "AppleLanguages") as? [String])?.first
            .flatMap { Locale.Language(identifier: $0).languageCode?.identifier } ?? "system"
        if let books = try? BookStorage.loadAllBooks() {
            payload.epubCount = books.filter { $0.resolvedContentType == .epub }.count
            payload.mangaCount = books.filter { $0.resolvedContentType == .mokuro }.count
        }
        let dictionary = DictionaryManager.shared
        payload.dictionaryCount = dictionary.termDictionaries.count + dictionary.frequencyDictionaries.count + dictionary.pitchDictionaries.count
        payload.cloudOnlyCount = HttpSyncCloudBooks.shared.records.count
        payload.httpSyncEnabled = HttpSyncSettingsStore.shared.isConfigured
        let defaults = UserDefaults.standard
        // This app has no Google Drive sync; the report format it shares with Android keeps the field.
        payload.driveSyncEnabled = false
        payload.readerContinuous = defaults.object(forKey: "continuousMode") as? Bool ?? false
        payload.readerVertical = defaults.object(forKey: "verticalWriting") as? Bool ?? true
        return payload
    }
}
