//
//  VideoOpenedFile.swift
//  Hoshi Reader
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import UniformTypeIdentifiers
import ViewerCore

/// A file another app hands over, from Files, a share sheet or Finder: does it belong to Video
/// rather than to the bookshelf?
nonisolated enum VideoOpenedFile {
    /// Supported file types shared by Files, folder imports and Book Sync. The app declares the first two, but a file can still
    /// arrive with its type unresolved, so the extension decides as well.
    private static let containers: Set<String> = ["mkv", "webm", "flv", "wmv", "ogv", "avi", "ts", "m2ts", "mp4", "mov", "m4v"]

    static func isVideo(_ url: URL) -> Bool {
        let name = url.pathExtension.lowercased()
        if containers.contains(name) { return true }
        return UTType(filenameExtension: name)?.conforms(to: .movie) == true
    }

    static func accepts(_ url: URL) -> Bool {
        let name = url.pathExtension.lowercased()
        if SubtitleSelection.extensions.contains(name) { return true }
        return isVideo(url)
    }

    /// Shared by the track chooser and importer. Files accepts generic data for
    /// subtitle providers, so unrelated files must not count as movies or tracks.
    /// Call while the file provider grants are held.
    struct Selection {
        let urls: [URL]
        let videos: [URL]
        let subtitles: [URL]

        init(_ picked: [URL]) {
            var videos: [URL] = [], tracks: [URL] = []
            urls = picked.filter { url in
                if url.hasDirectoryPath { return true }
                if SubtitleSelection.extensions.contains(url.pathExtension.lowercased()) {
                    tracks.append(url)
                    return true
                }
                if !VideoOpenedFile.isVideo(url) {
                    let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentTypeKey])
                    if info?.isDirectory == true { return true }
                    guard info?.contentType?.conforms(to: .movie) == true else { return false }
                }
                videos.append(url)
                return true
            }
            self.videos = videos
            self.subtitles = tracks
        }
    }

    static func needsTranslationChoice(_ picked: [URL]) -> Bool {
        guard picked.count >= 3,
              picked.contains(where: { $0.pathExtension.lowercased() == "srt" }) else { return false }
        let granted = picked.filter { $0.startAccessingSecurityScopedResource() }
        defer { granted.forEach { $0.stopAccessingSecurityScopedResource() } }
        let selection = Selection(picked)
        return selection.urls.count == 3 && selection.videos.count == 1 && selection.subtitles.count == 2
            && !selection.subtitles.contains(where: SubtitleSelection.isTranslationSidecar)
    }

    /// Removes a transient copy iOS placed into `Documents/Inbox` (for example from AirDrop or a
    /// share sheet) once the Video library has imported it. Never touches files outside `Inbox`.
    static func removeInboxCopy(
        _ source: URL,
        documentsDirectory: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    ) {
        guard let documents = documentsDirectory else { return }
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let file = source.standardizedFileURL.resolvingSymlinksInPath()
        guard file.deletingLastPathComponent() == inbox else { return }
        try? FileManager.default.removeItem(at: file)
    }
}
