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
