// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Author-supplied examples are optional. Import through the usual library flows, never
/// copy any media at launch or offer a video whose tracks are missing from this build.
nonisolated struct BundledMedia {
    static let samples = BundledMedia(directory: Bundle.main.resourceURL)
    let audio: URL?
    let video: [URL]?

    init(directory: URL?) {
        func file(_ name: String) -> URL? {
            guard let url = directory?.appendingPathComponent(name),
                  let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, (info.fileSize ?? 0) > 0 else { return nil }
            return url
        }
        audio = file("Seiun Sample.mp3")
        if let movie = file("Seiun Sample.mp4"),
           let japanese = file("Seiun Sample.ja.srt"),
           let translation = file("Seiun Sample.translated.srt") {
            video = [movie, japanese, translation]
        } else {
            video = nil
        }
    }
}
