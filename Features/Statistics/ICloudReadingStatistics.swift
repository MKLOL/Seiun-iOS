import CloudKit
import Foundation

@MainActor @Observable final class ICloudReadingStatistics {
    static let shared = ICloudReadingStatistics()
    private static let accountKey = "privateReadingStatistics.account"
    private(set) var enabled: Bool
    private(set) var working = false
    private(set) var message = ""
    private(set) var books: [String: [ICloudStatisticsDay]] = [:]
    private var visibleDays: [String: ICloudStatisticsDay] = [:]
    private let defaults: UserDefaults
    private let makeCloud: () -> any ICloudStatisticsTransport
    private let library: () throws -> URL
    private var account: String? { defaults.string(forKey: Self.accountKey) }
    private var running: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var foreground = true
    private var previousScan = ICloudStatisticsDay.LocalScan()
    private var changedDuringSync = false
    private var generation = 0
    private var retries = 0
    private var nextNetworkAttempt = Date.distantPast
    private var pendingAuthorization = false
    private var observers: [NSObjectProtocol] = []

    init(defaults: UserDefaults = .standard, notifications: NotificationCenter = .default,
         makeCloud: @escaping () -> any ICloudStatisticsTransport = { ICloudStatisticsDatabase() },
         library: @escaping () throws -> URL = { try BookStorage.getBooksDirectory() }) {
        self.defaults = defaults
        self.makeCloud = makeCloud
        self.library = library
        self.enabled = defaults.string(forKey: Self.accountKey) != nil
        observers.append(notifications.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.accountMayHaveChanged() }
        })
        observers.append(notifications.addObserver(forName: .readingStatisticsChanged, object: nil, queue: .main) { [weak self] notification in
            // A cloud projection update only needs to refresh views. The disk reader publishes
            // changes with a root URL including imports and restored HTTP history.
            guard notification.object is URL else { return }
            Task { @MainActor in self?.localHistoryChanged() }
        })
    }

    func setEnabled(_ value: Bool) {
        cancel()
        retries = 0
        nextNetworkAttempt = .distantPast
        if value {
            enabled = true
            pendingAuthorization = true
            synchronize(authorize: true)
        } else {
            defaults.removeObject(forKey: Self.accountKey)
            enabled = false
            pendingAuthorization = false
            message = ""
            publish([:])
        }
    }

    func onForeground() {
        foreground = true
        if enabled && running == nil { synchronize(authorize: pendingAuthorization) }
    }

    func onBackground() {
        foreground = false
        timer?.cancel()
        timer = nil
    }

    private func accountMayHaveChanged() {
        // The opt-in was for the account present at the tap. Never carry it across
        // a sign-in change while CloudKit is still resolving that account.
        if pendingAuthorization {
            setEnabled(false)
            message = ICloudStatisticsError.accountChanged.localizedDescription
            return
        }
        cancel()
        publish([:])
        if enabled && foreground { synchronize() }
    }

    private func cancel() {
        generation += 1
        running?.cancel()
        timer?.cancel()
        running = nil
        timer = nil
        working = false
        changedDuringSync = false
    }

    private func localHistoryChanged() {
        guard enabled, foreground else { return }
        if working { changedDuringSync = true }
        else { schedule(after: 10, preserveEarlier: true) }
    }

    private var deadline: Date?
    private func schedule(after seconds: TimeInterval, preserveEarlier: Bool = false) {
        guard foreground, enabled else { return }
        let delay = max(seconds, nextNetworkAttempt.timeIntervalSinceNow)
        let next = Date.now.addingTimeInterval(delay)
        if preserveEarlier, timer != nil, let deadline, deadline <= next { return }
        timer?.cancel()
        deadline = next
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.synchronize()
        }
    }

    private func publish(_ days: [String: ICloudStatisticsDay]) {
        guard visibleDays != days else { return }
        visibleDays = days
        books = Dictionary(grouping: days.values, by: \.group).mapValues { $0.sorted { $0.date == $1.date ? $0.book < $1.book : $0.date < $1.date } }
        NotificationCenter.default.post(name: .readingStatisticsChanged, object: nil)
    }

    @discardableResult func synchronize(authorize: Bool = false) -> Task<Void, Never>? {
        guard enabled, running == nil else { return running }
        if nextNetworkAttempt > .now {
            schedule(after: nextNetworkAttempt.timeIntervalSinceNow)
            return nil
        }
        timer?.cancel()
        timer = nil
        working = true
        let current = generation
        running = Task {
            var wait: TimeInterval = 180
            defer {
                if current == generation {
                    working = false
                    running = nil
                    if changedDuringSync { wait = min(wait, 10); changedDuringSync = false }
                    schedule(after: wait)
                }
            }
            do {
                let cloud = makeCloud()
                let id = try await cloud.account()
                try validate(current)
                if authorize {
                    defaults.set(id, forKey: Self.accountKey)
                    pendingAuthorization = false
                } else if id != account {
                    throw ICloudStatisticsError.accountChanged
                }
                let old = try await ICloudStatisticsCache.load(account: id)
                try validate(current)
                publish(old.days)
                try await cloud.prepareZone()
                var cache = try await cloud.pull(old)
                guard try await cloud.account() == id else { throw ICloudStatisticsError.accountChanged }
                try validate(current)
                try await cache.persist(account: id)
                try validate(current)
                publish(cache.days)
                let directory = try library()
                let local = try await ICloudStatisticsDay.localDays(directory: directory, previous: previousScan)
                try validate(current)
                previousScan = local
                guard try await cloud.account() == id else { throw ICloudStatisticsError.accountChanged }
                try validate(current)
                if try await cloud.push(local.days, cached: cache, account: id) {
                    cache = try await cloud.pull(cache)
                    guard try await cloud.account() == id else { throw ICloudStatisticsError.accountChanged }
                    try validate(current)
                    try await cache.persist(account: id)
                    try validate(current)
                    publish(cache.days)
                }
                if local.incomplete { throw ICloudStatisticsError.unreadableLocalHistory }
                retries = 0
                message = local.waitingForFormat
                    ? "Some history stays on this device until the book format is known."
                    : "Last synced " + Date.now.formatted(date: .abbreviated, time: .shortened)
            } catch {
                guard current == generation, !Task.isCancelled else { return }
                if (error as? ICloudStatisticsError) == .signedOut { publish([:]) }
                if account == nil || (error as? ICloudStatisticsError) == .accountChanged {
                    enabled = false
                    pendingAuthorization = false
                    defaults.removeObject(forKey: Self.accountKey)
                    publish([:])
                }
                message = error.localizedDescription
                retries = min(retries + 1, 6)
                let requestedDelay = (error as? CKError)?.retryAfterSeconds ?? 0
                wait = max(requestedDelay, pow(2.0, Double(retries)) * 5)
                nextNetworkAttempt = Date.now.addingTimeInterval(wait)
            }
        }
        return running
    }

    private func validate(_ current: Int) throws {
        try Task.checkCancellation()
        guard current == generation, enabled else { throw CancellationError() }
    }
}
