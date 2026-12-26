import Foundation

/// Keep the existing session identifier and attach the current account at each lifecycle event.
/// Before first unlock the Keychain is unavailable. Active tasks must survive that window.
@MainActor enum HttpSyncBackgroundDownloads {
    static let identifier = "com.ristache.seiun.books.downloads"
    static let shared = BookSyncBackgroundDownloads(
        identifier: identifier,
        currentAccount: {
            let settings = HttpSyncSettingsStore.shared
            return settings.isKeychainLocked ? nil : settings.currentConfig()
        },
        didFinishEvents: { HttpSyncManager.shared.syncInBackground() }
    )
}
