import Foundation

/// Where an episode's playable recording, transcript and saved positions live.
///
/// `PodcastPlayback` and the transcript screen read through this, so the same player serves
/// both the signed-in server library and audio the reader imported onto this device.
@MainActor protocol PodcastMediaLibrary: AnyObject {
    /// False when nothing may be read, such as a server library whose access was withdrawn.
    var enabled: Bool { get }
    /// The owner of the files. Playback keeps the value it started with, so a position is
    /// never written into a different owner's folder after a switch.
    var account: String? { get }
    /// File checks made for a view should be repeated.
    func mediaChanged()
    func audioURL(account: String, id: String, original: Bool) -> URL?
    func hasMedia(_ id: String, original: Bool) -> Bool
    func transcriptURL(_ id: String) -> URL?
    func transcript(_ id: String) -> PodcastTranscript?
    func transcriptRevision(_ id: String) -> Int
    func position(account: String, id: String, original: Bool) -> Double
    func savePosition(_ value: Double, account: String, id: String, original: Bool)
    func missingMediaMessage(original: Bool) -> String
}

extension PodcastMediaLibrary {
    // Downloaded lessons are immutable while open. Local recordings can gain new text.
    func transcriptRevision(_ id: String) -> Int { 0 }
}

extension PodcastStore: PodcastMediaLibrary {
    func mediaChanged() { revision += 1 }
    func transcriptURL(_ id: String) -> URL? {
        guard enabled, let account else { return nil }
        return files.transcript(account: account, id: id)
    }
    func audioURL(account: String, id: String, original: Bool) -> URL? {
        original ? files.originalAudio(account: account, id: id) : files.audio(account: account, id: id)
    }
    func hasMedia(_ id: String, original: Bool) -> Bool {
        original ? isTranscriptDownloaded(id) : isDownloaded(id)
    }
    func position(account: String, id: String, original: Bool) -> Double {
        files.position(account: account, id: id, original: original)
    }
    func savePosition(_ value: Double, account: String, id: String, original: Bool) {
        files.savePosition(value, account: account, id: id, original: original)
    }
    func missingMediaMessage(original: Bool) -> String {
        original ? "The downloaded transcript or original recording is missing. Download it again."
                 : "The downloaded lesson is missing. Download it again."
    }
}
