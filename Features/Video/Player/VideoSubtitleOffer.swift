// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

extension View {
    /// Folder imports stay in the library. Offer a single opt-in for the files still
    /// missing Japanese subtitles after sidecar matching is complete.
    func videoSubtitleOffer(library: VideoLibraryStore, active: Bool) -> some View {
        let offers = library.pendingSubtitleOffers
        let title = offers.count == 1 ? "Generate Japanese subtitles for “\(offers[0].title)”?"
            : "Generate Japanese subtitles for \(offers.count) videos?"
        return alert(title, isPresented: Binding(get: { active && !library.pendingSubtitleOffers.isEmpty },
                                                 set: { if !$0 { library.pendingSubtitleOffers = [] } }),
                     presenting: offers) { movies in
            Button("Generate") {
                for movie in movies { LocalPodcastTranscriptions.shared.startVideo(movie, store: library) }
            }
            Button("Not now", role: .cancel) {}
        } message: { _ in
            Text("These files have no Japanese subtitles. Apple’s on-device speech recognition may need to download a language model. Keep the app open while it works.")
        }
    }
}

struct VideoSubtitleOffer: View {
    let movie: LocalMovie
    let library: VideoLibraryStore
    let controlsVisible: Bool
    let addFile: () -> Void
    private let queue = LocalPodcastTranscriptions.shared
    @State private var declined = false

    var body: some View {
        if (!declined && (controlsVisible || queue.isSupported)) || queue.states[VideoSpeechJob.key(movie.id)] != nil { panel }
    }

    private var panel: some View {
        let state = queue.states[VideoSpeechJob.key(movie.id)]
        return VStack(spacing: 6) {
            switch state {
            case .waiting: Text("Waiting to transcribe…")
            case .extractingAudio: ProgressView("Preparing audio…")
            case .preparingModel(let value):
                ProgressView("Preparing Apple’s Japanese speech model…", value: value)
            case .transcribing(let value):
                ProgressView("Generating Japanese subtitles · \(Int(value * 100))%", value: value)
            case .failed(let message): Text(message).foregroundStyle(.orange)
            case nil:
                if queue.isSupported {
                    Text("Generate Japanese subtitles?").font(.subheadline.bold())
                    Text("Apple processes speech on this device and may download a language model.")
                        .foregroundStyle(.secondary)
                } else if !queue.isSupported {
                    Text("Automatic subtitles need iOS 26 or later.").foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 12) {
                if queue.isBusy(VideoSpeechJob.key(movie.id)) {
                    Button("Cancel") { queue.cancelVideo(movie.id) }
                } else if queue.isSupported {
                    Button(state == nil ? "Generate" : "Try again") {
                        queue.startVideo(movie, store: library)
                    }
                    .seiunProminentButton()
                    .accessibilityIdentifier("video-generate-subtitles")
                }
                if !queue.isBusy(VideoSpeechJob.key(movie.id)) {
                    Button("Not now") {
                        queue.cancelVideo(movie.id)
                        declined = true
                    }
                }
                Button("Add subtitles…", action: addFile)
                    .accessibilityIdentifier("video-add-subtitles")
            }
            .buttonStyle(.bordered)
        }
        .tint(Color.seiunAccent)
        .font(.caption)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 460)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
    }
}
