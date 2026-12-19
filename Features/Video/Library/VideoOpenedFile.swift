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
    /// Containers iOS has no type for. The app declares the first two, but a file can still
    /// arrive with its type unresolved, so the extension decides as well.
    private static let containers: Set<String> = ["mkv", "webm", "flv", "wmv", "ogv"]

    static func accepts(_ url: URL) -> Bool {
        let name = url.pathExtension.lowercased()
        if SubtitleSelection.extensions.contains(name) || containers.contains(name) { return true }
        return UTType(filenameExtension: name)?.conforms(to: .movie) == true
    }
}
