import SwiftUI

/// Which podcasts the tab shows. Everyone has their own recordings; lessons from a library
/// account appear as a second source only while that account offers them.
nonisolated enum PodcastSource: String {
    case device, library
    static let key = "podcastSource"
}

struct PodcastsTab: View {
    @AppStorage(PodcastSource.key) private var source = PodcastSource.device.rawValue

    var body: some View {
        if PodcastStore.shared.enabled, source == PodcastSource.library.rawValue {
            PodcastsView()
        } else {
            LocalPodcastsView()
        }
    }
}

/// Shown in both lists' navigation bars so the reader can move between the two sources.
struct PodcastSourcePicker: ToolbarContent {
    @AppStorage(PodcastSource.key) private var source = PodcastSource.device.rawValue

    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            if PodcastStore.shared.enabled {
                Picker("Podcast source", selection: $source) {
                    Text("My audio").tag(PodcastSource.device.rawValue)
                    Text("Lessons").tag(PodcastSource.library.rawValue)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 240)
                .accessibilityIdentifier("podcast-source")
            }
        }
    }
}
