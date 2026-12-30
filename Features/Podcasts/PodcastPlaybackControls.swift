import SwiftUI

struct PodcastPlaybackControls: View {
    @Bindable var playback: PodcastPlayback
    @State private var scrubbing = false
    @State private var scrubPosition: Double?
    @State private var visibilityID = UUID()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let ceiling = max(1, playback.duration)
        VStack(spacing: 8) {
            // A finger drag previews its position and seeks once on release; every seek is
            // sample-accurate and saves the position. VoiceOver adjusts the value without an
            // editing session, so those changes seek at once.
            Slider(value: Binding(get: {
                let raw = scrubPosition ?? playback.position
                return min(ceiling, max(0, raw.isFinite ? raw : 0))
            }, set: { value in
                if scrubbing { scrubPosition = value } else { playback.seek(to: value) }
            }), in: 0...ceiling) { editing in
                scrubbing = editing
                if !editing, let target = scrubPosition { scrubPosition = nil; playback.seek(to: target) }
            }
                .accessibilityLabel("Playback position")
            HStack {
                Text(StatisticsMath.duration(scrubPosition ?? playback.position)).monospacedDigit()
                Spacer()
                Text(StatisticsMath.duration(playback.duration)).monospacedDigit()
            }.font(.caption)
            ZStack {
                HStack(spacing: 32) {
                    Button { playback.seek(to: playback.position - 15) } label: { Image(systemName: "gobackward.15") }.accessibilityLabel("Back 15 seconds")
                    Button { playback.toggle() } label: { Image(systemName: playback.playing ? "pause.fill" : "play.fill") }
                        .accessibilityLabel(playback.playing ? "Pause" : "Play")
                        .accessibilityIdentifier("podcast-play-pause")
                    Button { playback.seek(to: playback.position + 15) } label: { Image(systemName: "goforward.15") }.accessibilityLabel("Forward 15 seconds")
                }.font(.title2).buttonStyle(.borderless)
                HStack {
                    Spacer()
                    Menu {
                        Picker("Speed", selection: $playback.speed) {
                            ForEach(PodcastPlayback.speeds, id: \.self) { Text("\($0.formatted())×").tag($0) }
                        }
                    } label: {
                        Text("\(playback.speed.formatted())×")
                            .font(.subheadline.monospacedDigit())
                            .frame(minWidth: 44, minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Playback speed")
                }
            }.frame(maxWidth: .infinity)
        }
        .tint(Color.seiunAccent)
        .onChange(of: scenePhase, initial: true) { _, phase in
            playback.setStudyVisible(phase == .active, view: visibilityID)
        }
        .onDisappear { playback.setStudyVisible(false, view: visibilityID) }
    }
}
