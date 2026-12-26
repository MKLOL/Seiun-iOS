import Foundation

@MainActor enum PodcastDownloads {
    static let identifier = "com.ristache.seiun.podcasts.downloads"
    static let shared = BookSyncPodcastDownloads(identifier: identifier) { PodcastStore.shared }
}

extension PodcastStore: BookSyncPodcastDestination {
    var validatedAccount: String? { files.validatedAccount }

    func stageTranscript(_ file: URL, account: String, id: String) throws {
        try files.stageTranscript(file, account: account, id: id)
    }

    func installAudio(_ file: URL, account: String, id: String, original: Bool) throws {
        try files.installAudio(file, account: account, id: id, original: original)
    }
}
