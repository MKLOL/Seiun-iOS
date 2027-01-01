#if DEBUG
import SwiftUI
import CHoshiDicts
import CxxStdlib

/// Opt-in synthetic content for UI automation. No server, credentials, real books or recordings.
struct PodcastTranscriptUITestFixture: View {
    // The real library owns one player across redraws. Build this disposable
    // recording once per UI test process too. Rebuilding the app scene must
    // neither remove the open file nor swap in an unprepared player.
    static let shared = PodcastTranscriptUITestFixture()

    private let episode: PodcastEpisode
    private let store: any PodcastMediaLibrary
    private let playback: PodcastPlayback
    private let lookup: PodcastTranscriptLookup
    private let restoreRecording: (() -> Void)?

    private init() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("podcast-ui-fixture")
        try? FileManager.default.removeItem(at: root)
        let files = PodcastFiles(root: root)
        let config = HttpSyncConfig(baseURL: "https://fixture.invalid", token: "synthetic")
        let account = PodcastRules.account(baseURL: config.baseURL, token: config.token)
        let id = String(repeating: "a", count: 64)
        episode = PodcastEpisode(id: id, title: "Podcast transcript", publishedAt: "2026-10-01", status: "ready", transcript: true)
        files.validatedAccount = account
        let lines = (0..<24).map { (index: Int) -> PodcastTranscriptLine in
            let text = index == 0 ? "例えば、読みながら言葉を覚えます。世界中の話を聞きます。" : "本を読みます。日本語を勉強します。"
            let start = Double(index * 10)
            return PodcastTranscriptLine(start: start, end: start + 8, text: text, english: "I read books. I study Japanese.")
        }
        let transcript = PodcastTranscript(episode: id, duration: 240, lines: lines)
        var audio = Data("RIFF".utf8)
        func u32(_ value: Int) { var number = UInt32(value).littleEndian; withUnsafeBytes(of: &number) { audio.append(contentsOf: $0) } }
        func u16(_ value: Int) { var number = UInt16(value).littleEndian; withUnsafeBytes(of: &number) { audio.append(contentsOf: $0) } }
        let bytes = 240 * 8_000 * 2
        u32(36 + bytes); audio.append(Data("WAVEfmt ".utf8)); u32(16)
        u16(1); u16(1); u32(8_000); u32(16_000); u16(2); u16(16)
        audio.append(Data("data".utf8)); u32(bytes); audio.append(Data(count: bytes))
        if HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_PODCAST_MISSING_AUDIO"] == "1" {
            // Recover two real local recordings in an isolated library, then
            // remove one audio file while retaining its index and transcript.
            let otherID = String(repeating: "b", count: 64)
            do {
                for key in [id, otherID] {
                    let folder = root.appendingPathComponent(key)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try audio.write(to: folder.appendingPathComponent("audio.wav"))
                }
                let local = LocalPodcastLibrary(root: root)
                try local.saveTranscript(transcript, id: id)
                let target = local.audioURL(id)!
                try FileManager.default.removeItem(at: target)
                let player = PodcastPlayback(store: local)
                player.resumeOriginal(local.episodes.first { $0.id == otherID }!.episode)
                store = local
                playback = player
                restoreRecording = { try? audio.write(to: target, options: .atomic) }
            } catch {
                preconditionFailure("Could not prepare missing recording fixture: \(error)")
            }
        } else {
            try? PodcastRules.encoder().encode(transcript).write(to: files.transcript(account: account, id: id)!)
            try? audio.write(to: files.originalAudio(account: account, id: id)!)
            store = PodcastStore(files: files, configuration: { config })
            playback = PodcastPlayback(store: store)
            restoreRecording = nil
        }
        lookup = PodcastTranscriptLookup { query, _, _ in
            guard query.hasPrefix("本") else { return LookupSnapshot(results: [], styles: [:]) }
            var result = LookupResult()
            result.matched = std.string("本"); result.term.expression = std.string("本"); result.term.reading = std.string("ほん")
            return LookupSnapshot(results: [result], styles: [:])
        }
    }

    var body: some View {
        NavigationStack { PodcastTranscriptView(episode: episode, store: store, playback: playback, lookup: lookup) }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let restoreRecording {
                    Button("Restore test recording", action: restoreRecording)
                        .accessibilityValue(playback.playing && playback.episode?.id != episode.id && playback.error == nil
                            ? "Other playing" : "Other inactive")
                }
            }
    }
}
#endif
