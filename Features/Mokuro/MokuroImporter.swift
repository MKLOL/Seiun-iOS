//
//  MokuroImporter.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Imports a mokuro manga volume into a Hoshi book directory. Ported from the Android
//  `MokuroImporter`. Mokuro's output for one volume is a `.mokuro` JSON file plus a folder of
//  page images; this importer accepts that output as a `.zip`/`.cbz` bundle or a picked
//  folder and produces the canonical on-disk layout under `Books/<safeTitle>/`:
//
//   - `mokuro.json`: the `.mokuro` JSON with every page's `img_path` rewritten to
//     `images/<basename>` so it resolves against the book directory. Unknown fields are
//     preserved verbatim.
//   - `images/`: every page image, flattened to basenames.
//   - `cover.jpg`: a downsampled thumbnail of page 1 (bookshelf cover).
//   - `metadata.json` / `bookinfo.json`: the shared Hoshi sidecars.
//

import EPUBKit
import Foundation

nonisolated enum MokuroImportError: LocalizedError {
    case noMokuroFile
    case noPages
    case missingImage(String)
    case unreadable(Error)

    var errorDescription: String? {
        switch self {
        case .noMokuroFile:
            return "The manga’s text layer is missing. Reimport the page images to create a new one."
        case .noPages:
            return "The mokuro file contains no pages."
        case .missingImage(let path):
            return "Page image referenced by the mokuro file is missing: \(path)"
        case .unreadable(let error):
            return "Could not import manga: \(error.localizedDescription)"
        }
    }
}

/// A single executor serializes publishing. Consent and recognition can suspend, but
/// choosing a destination and publishing a finished volume never interleave.
actor MokuroImportWorker {
    static let shared = MokuroImportWorker()
    typealias Operation = @Sendable (URL, URL) throws -> BookMetadata
    private let operation: Operation?

    init(operation: Operation? = nil) {
        self.operation = operation
    }

    func importBundle(from source: URL, booksDirectory: URL) throws -> BookMetadata {
        if let operation { return try operation(source, booksDirectory) }
        return try MokuroImporter.importBundle(from: source, booksDirectory: booksDirectory)
    }

    /// Only the interactive shelf can offer OCR. A supplied sidecar always wins,
    /// including a damaged one, so the reader knows to repair the source.
    func importForShelf(from source: URL, booksDirectory: URL,
                        recognize: @escaping MangaOCR.Recognizer = MangaOCR.recognize,
                        consent: @MainActor @Sendable () async throws -> MangaOCR.Mode,
                        progress: @MainActor @Sendable (Int, Int) -> Void) async throws -> BookMetadata {
        if let operation { return try operation(source, booksDirectory) }
        let staged = try MokuroImporter.StagedVolume(source)
        defer { staged.close() }
        if let sidecar = staged.sidecar {
            return try staged.publish(sidecar: sidecar, books: booksDirectory)
        }
        let images = MangaOCR.images(in: staged.files)
        guard !images.isEmpty else { throw MangaOCR.Failure.noImages }
        try Task.checkCancellation()
        let mode = try await consent()
        let data = try await MangaOCR.sidecar(title: staged.title, root: staged.root, images: images,
                                             mode: mode, recognize: recognize, progress: progress)
        return try MokuroImporter.assembleBook(staging: staged.root, sourceRoot: staged.root, rawData: data,
                                               fallbackName: staged.title, booksDirectory: booksDirectory)
    }
}

nonisolated struct MokuroImporter {
    enum Mode { case ordinary, welcome, recoverWelcome }

    /// Hidden folders in Books that hold a volume until it is complete.
    static let stagingPrefix = ".MokuroImport-"
    /// The `.mokuro` JSON file extension.
    private static let mokuroExtension = "mokuro"
    /// Book-root-relative directory page images are flattened into.
    private static let imagesDir = FileNames.mokuroImages

    /// Imports a `.zip`/`.cbz` bundle or a folder containing a `.mokuro` sidecar + images into
    /// the Books directory, writing the canonical `mokuro.json`, `images/`, a downsampled
    /// `cover.jpg`, `metadata.json` (with `contentType = .mokuro` and `importedAt`), and
    /// `bookinfo.json` (with `characterCount = page count` so the bookshelf progress bar is
    /// page-based). Reuse an existing volume only when its scans, page order and text match
    /// or it already has a higher-quality text layer for the same sequence of scans.
    @MainActor static func importBundle(from sourceURL: URL) throws -> BookMetadata {
        try importBundle(from: sourceURL, booksDirectory: BookStorage.getBooksDirectory())
    }

    /// Filesystem-only entry point. Resolve app storage on the caller's actor, then perform
    /// expensive archive/image work without touching the main-actor BookStorage caches.
    static func importBundle(from sourceURL: URL, booksDirectory: URL,
                             mode: Mode = .ordinary) throws -> BookMetadata {
        let staged = try StagedVolume(sourceURL)
        defer { staged.close() }
        guard let sidecar = staged.sidecar else { throw MokuroImportError.noMokuroFile }
        return try staged.publish(sidecar: sidecar, books: booksDirectory, mode: mode)
    }

    /// Keep security-scoped access and a single extraction alive while the reader
    /// decides whether to recognize text. Cancellation follows the same cleanup path.
    fileprivate struct StagedVolume {
        private let source: URL
        private let scoped: Bool
        private let temporary: Bool
        let root: URL
        let files: [URL]
        let title: String

        init(_ source: URL) throws {
            self.source = source
            scoped = source.startAccessingSecurityScopedResource()
            var directory: ObjCBool = false
            FileManager.default.fileExists(atPath: source.path, isDirectory: &directory)
            temporary = !directory.boolValue
            if temporary {
                root = FileManager.default.temporaryDirectory.appendingPathComponent("MokuroImport-\(UUID())", isDirectory: true)
                do {
                    try EPUBKit.ArchiveExtractor.unzip(source, to: root)
                } catch {
                    try? FileManager.default.removeItem(at: root)
                    if scoped { source.stopAccessingSecurityScopedResource() }
                    throw MokuroImportError.unreadable(error)
                }
            } else {
                root = source
            }
            files = allFiles(in: root)
            title = (temporary ? source.deletingPathExtension() : source).lastPathComponent.nonBlank ?? "Manga"
        }

        var sidecar: URL? {
            findMokuroFile(in: root, files: files) ?? (temporary ? MokuroLinkDownload.companion(for: source) : nil)
        }

        func publish(sidecar: URL, books: URL,
                     mode: Mode = .ordinary) throws -> BookMetadata {
            let data: Data
            do { data = try Data(contentsOf: sidecar) }
            catch { throw MokuroImportError.unreadable(error) }
            // Catalog text sits beside the downloaded CBZ. Its page references are relative
            // to the extracted archive, never to the external download directory.
            let parent = sidecar.deletingLastPathComponent()
            let external = temporary && parent == source.deletingLastPathComponent()
            // A standard Mokuro export puts vol1.mokuro beside vol1/ and reuses
            // filenames like 001.jpg in every volume. Bind the scans to this sidecar.
            let sibling = sidecar.deletingPathExtension()
            let info = external ? nil : (try? sibling.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]))
            let imageFolder = info?.isDirectory == true && info?.isSymbolicLink == false ? sibling : nil
            return try assembleBook(staging: root, sourceRoot: external ? root : parent, rawData: data,
                                    fallbackName: sibling.lastPathComponent, imageFolder: imageFolder,
                                    booksDirectory: books, mode: mode)
        }

        func close() {
            if temporary { try? FileManager.default.removeItem(at: root) }
            if scoped { source.stopAccessingSecurityScopedResource() }
        }
    }

    // MARK: - Assembly

    fileprivate static func assembleBook(staging: URL, sourceRoot: URL, rawData: Data, fallbackName: String,
                                          imageFolder: URL? = nil, booksDirectory: URL,
                                          mode: Mode = .ordinary) throws -> BookMetadata {
        try Task.checkCancellation()
        let fileManager = FileManager.default
        // Decode a typed model for the reader and preserve unknown fields in the rewritten JSON.
        let rawMokuro: RawMokuro
        do {
            rawMokuro = try JSONDecoder().decode(RawMokuro.self, from: rawData)
        } catch {
            throw MokuroImportError.unreadable(error)
        }
        guard !rawMokuro.pages.isEmpty else {
            throw MokuroImportError.noPages
        }

        guard
            let rootObject = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any],
            let pageObjects = rootObject["pages"] as? [[String: Any]],
            !pageObjects.isEmpty
        else {
            throw MokuroImportError.noPages
        }

        let title = rawMokuro.volume?.nonBlank
            ?? rawMokuro.title?.nonBlank
            ?? fallbackName

        // First pass: resolve every page image against the source layout and plan its
        // flattened destination basename. Fail before touching the target directory so a
        // partial book is never left on disk. `plannedImages` preserves insertion order.
        var plannedBasenames: [String] = []
        var plannedSources: [String: URL] = [:]
        var takenBasenames: Set<String> = []
        var rewrittenPages = pageObjects
        let imageRoots = imageFolder.map { [$0, sourceRoot] } ?? [sourceRoot]
        var fallbackIndex: PageImageIndex?

        for (idx, page) in pageObjects.enumerated() {
            try Task.checkCancellation()
            guard let imgPath = (page["img_path"] as? String)?.nonBlank else {
                throw MokuroImportError.missingImage("(page \(idx) has no img_path)")
            }
            guard let sourceImage = locatePageImage(imgPath, roots: imageRoots, searchRoot: imageFolder ?? staging,
                                                    fallbackIndex: &fallbackIndex) else {
                throw MokuroImportError.missingImage(imgPath)
            }
            let basename = uniqueBasename(sourceImage.lastPathComponent, taken: takenBasenames)
            takenBasenames.insert(basename.lowercased())
            plannedBasenames.append(basename)
            plannedSources[basename] = sourceImage
            rewrittenPages[idx]["img_path"] = "\(imagesDir)/\(basename)"
        }

        var rewrittenRoot = rootObject
        rewrittenRoot["pages"] = rewrittenPages
        let bundledWelcome = mode != .ordinary
        let upgradingWelcome = bundledWelcome && WelcomeManga.needsUpgrade
        var recovered: BookMetadata?

        // A higher-quality text layer deserves its own volume without overwriting
        // bookmarks, translations or the sync identity of the existing one. Check every
        // book, so an upgrade only creates one additional copy and a volume that sync
        // installed under its sync ID is found too.
        let booksDir = booksDirectory
        // Leave the normal folder and its cross-device sync ID free for personal imports.
        let safeTitle = sanitizeFileName(bundledWelcome ? "\(title) (Sample)" : title)
        let incoming = TextSource(seiunTextSource: rootObject["seiunTextSource"] as? String)
        var usedSyncIds: Set<String> = []
        let folders = try? fileManager.contentsOfDirectory(at: booksDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        for candidate in folders ?? [] {
            try Task.checkCancellation()
            guard let existing = loadSidecar(BookMetadata.self, root: candidate, name: FileNames.metadata) else { continue }
            if let id = syncId(for: existing) { usedSyncIds.insert(id) }
            if existing.title == title, existing.resolvedContentType == .mokuro,
               loadSidecar(BookInfo.self, root: candidate, name: FileNames.bookinfo)?.characterCount == plannedBasenames.count,
               let previous = loadSidecar(TextSource.self, root: candidate, name: FileNames.mokuro),
               previous.quality >= incoming.quality {
                // Only the original installation can have a device receipt matching all
                // four files. A Files import or an edited sample must keep its own pages.
                if upgradingWelcome, existing.folder == candidate.lastPathComponent,
                   WelcomeManga.matches(id: existing.id, root: candidate) {
                    try upgradeWelcome(at: candidate, id: existing.id, images: plannedSources, text: rewrittenRoot)
                    return existing
                }
                // Different scans often share both a filename and a page count.
                let images = candidate.appendingPathComponent(imagesDir)
                let sameScans = try plannedSources.allSatisfy { name, source in
                    try Task.checkCancellation()
                    return fileManager.contentsEqual(atPath: source.path, andPath: images.appendingPathComponent(name).path)
                }
                guard sameScans else { continue }
                if bundledWelcome {
                    guard existing.folder == candidate.lastPathComponent else { continue }
                    if WelcomeManga.matches(id: existing.id, root: candidate) { return existing }
                    // A Books backup carries the flag but not the device's receipt. Only
                    // adopt a copy whose scans AND complete text layer match our archive.
                    // Prefer the current verified installation if it occurs later in the scan.
                    if existing.isBundledSample == true, existing.id != WelcomeManga.registeredID || upgradingWelcome,
                       matchesWelcomeText(root: candidate, expected: rewrittenRoot) {
                        recovered = existing
                    }
                } else if !existing.isLocalSample,
                          matchesImportedPages(root: candidate, expected: rewrittenPages,
                                               compareText: previous.quality == incoming.quality) {
                    return existing
                }
            }
        }
        if let recovered { return recovered }
        // A restore can race a deletion. Never create a volume from a recovery request.
        guard mode != .recoverWelcome else { throw CocoaError(.fileReadNoSuchFile) }
        // A folder whose sync ID another book holds is taken as well: the two would share a
        // reading position, and deleting either would delete both.
        var folderName = safeTitle
        var suffix = 1
        while folderName.caseInsensitiveCompare(FileNames.shelves) == .orderedSame
                || fileManager.fileExists(atPath: booksDir.appendingPathComponent(folderName).path(percentEncoded: false))
                || deriveSyncId(title, folderName: folderName).map(usedSyncIds.contains) == true {
            folderName = "\(safeTitle)-\(suffix)"
            suffix += 1
        }
        let destinationRoot = booksDir.appendingPathComponent(folderName)
        // Publish only a complete volume. A foreground shelf refresh must not discover
        // metadata while a background import is still copying its pages or sidecars.
        let targetRoot = booksDir.appendingPathComponent("\(Self.stagingPrefix)\(UUID())", isDirectory: true)

        do {
            // Copy images into images/.
            let imagesTarget = targetRoot.appendingPathComponent(imagesDir, isDirectory: true)
            try fileManager.createDirectory(at: imagesTarget, withIntermediateDirectories: true)
            for basename in plannedBasenames {
                try Task.checkCancellation()
                guard let source = plannedSources[basename] else { continue }
                let dest = imagesTarget.appendingPathComponent(basename)
                try? fileManager.removeItem(at: dest)
                try fileManager.copyItem(at: source, to: dest)
            }

            // Write the rewritten, unknown-field-preserving mokuro.json.
            let rewrittenData = try JSONSerialization.data(
                withJSONObject: rewrittenRoot,
                options: [.prettyPrinted]
            )
            let mokuroDest = targetRoot.appendingPathComponent(FileNames.mokuro)
            try rewrittenData.write(to: mokuroDest, options: .atomic)

            // Generate the cover from the first page image.
            let coverRelative = "Books/\(folderName)/cover.jpg"
            var coverPath: String?
            if let firstBasename = plannedBasenames.first {
                let firstImage = imagesTarget.appendingPathComponent(firstBasename)
                let coverDest = targetRoot.appendingPathComponent("cover.jpg")
                do {
                    try MokuroCover.generateThumbnail(from: firstImage, to: coverDest)
                    coverPath = coverRelative
                } catch {
                    // A cover failure should not abort the import; the bookshelf tolerates a
                    // nil cover. Leave coverPath nil.
                    coverPath = nil
                }
            }

            var metadata = BookMetadata(
                title: title,
                cover: coverPath,
                folder: folderName,
                lastAccess: bundledWelcome ? .distantPast : Date(),
                contentType: .mokuro,
                importedAt: rfc3339Now(),
                syncId: bundledWelcome ? nil : deriveSyncId(title, folderName: folderName)
            )
            if bundledWelcome { metadata.isBundledSample = true }
            try saveSidecar(metadata, root: targetRoot, name: FileNames.metadata)

            // Page-based progress: total = page count, no per-chapter info.
            let bookInfo = BookInfo(characterCount: plannedBasenames.count, chapterInfo: [:])
            try saveSidecar(bookInfo, root: targetRoot, name: FileNames.bookinfo)
            try Task.checkCancellation()
            try fileManager.moveItem(at: targetRoot, to: destinationRoot)
            BookStorage.invalidateBookTranslations(at: destinationRoot)

            return metadata
        } catch {
            // Clean up the partial book directory on any mid-way failure.
            try? fileManager.removeItem(at: targetRoot)
            throw error
        }
    }

    /// Stage the new artwork and its coordinates together, retaining the local UUID,
    /// bookmark, shelf order and all other sidecars. A failed upgrade leaves the old book.
    private static func upgradeWelcome(at root: URL, id: UUID, images: [String: URL],
                                       text: [String: Any]) throws {
        let files = FileManager.default
        let staged = root.deletingLastPathComponent().appendingPathComponent(stagingPrefix + UUID().uuidString)
        defer { try? files.removeItem(at: staged) }
        // BookStorage publishes bookmarks and metadata by atomic replacement.
        // Abort if a newer sidecar appeared while copying this volume.
        func snapshot() throws -> (UInt64, Date) {
            let info = try files.attributesOfItem(atPath: root.path)
            guard let inode = info[.systemFileNumber] as? UInt64,
                  let modified = info[.modificationDate] as? Date else { throw CocoaError(.fileReadCorruptFile) }
            return (inode, modified)
        }
        let original = try snapshot()
        try files.copyItem(at: root, to: staged)
        let pages = staged.appendingPathComponent(imagesDir)
        for directory in [staged, pages] {
            guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        for (name, source) in images {
            try Data(contentsOf: source).write(to: pages.appendingPathComponent(name), options: .atomic)
        }
        try JSONSerialization.data(withJSONObject: text, options: .prettyPrinted)
            .write(to: staged.appendingPathComponent(FileNames.mokuro), options: .atomic)
        try Task.checkCancellation()
        guard WelcomeManga.matches(id: id, root: root), try snapshot() == original else {
            throw CocoaError(.fileReadCorruptFile)
        }
        _ = try files.replaceItemAt(root, withItemAt: staged)
    }

    /// Scan bytes alone cannot distinguish corrected OCR or a change of page order.
    /// Compare the normalized page arrays, ignoring JSON key order and formatting.
    private static func matchesImportedPages(root: URL, expected: [[String: Any]], compareText: Bool) -> Bool {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(FileNames.mokuro), options: .mappedIfSafe),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pages = json["pages"] as? [[String: Any]], pages.count == expected.count else { return false }
        if compareText { return (pages as NSArray).isEqual(to: expected) }
        // Keep the better OCR already on disk when importing a lower-quality version.
        return zip(pages, expected).allSatisfy { old, new in
            old["img_path"] as? String == new["img_path"] as? String
        }
    }

    private static func matchesWelcomeText(root: URL, expected: [String: Any]) -> Bool {
        let url = root.appendingPathComponent(FileNames.mokuro)
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size < 4_000_000,
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let actual = try? JSONSerialization.data(withJSONObject: json, options: .sortedKeys),
              let bundled = try? JSONSerialization.data(withJSONObject: expected, options: .sortedKeys) else {
            return false
        }
        return actual == bundled
    }

    private struct TextSource: Decodable {
        let seiunTextSource: String?

        var quality: Int {
            switch seiunTextSource.flatMap(MangaOCR.Mode.init(rawValue:)) {
            case .images: 0
            case .fast: 1
            case .accurate: 2
            case nil: 3 // A supplied Mokuro sidecar takes precedence.
            }
        }
    }

    /// Fresh Codable reads avoid sharing BookStorage's main-actor remembered-decode cache.
    private static func loadSidecar<T: Decodable>(_ type: T.Type, root: URL, name: String) -> T? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func saveSidecar<T: Encodable>(_ value: T, root: URL, name: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        try encoder.encode(value).write(to: root.appendingPathComponent(name), options: .atomic)
    }

    // MARK: - Location helpers

    /// Finds the single `.mokuro` JSON file anywhere within `root`. If several are present (a
    /// multi-volume archive) the shallowest, then alphabetically-first, one wins so the choice
    /// is deterministic — matching Android's `findMokuroFile`.
    private static func findMokuroFile(in root: URL, files: [URL]) -> URL? {
        let candidates = files.filter {
            $0.pathExtension.lowercased() == mokuroExtension
        }
        guard !candidates.isEmpty else { return nil }
        return candidates.min { lhs, rhs in
            let lDepth = relativeDepth(of: lhs, under: root)
            let rDepth = relativeDepth(of: rhs, under: root)
            if lDepth != rDepth { return lDepth < rDepth }
            return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
        }
    }

    /// Built only for nonstandard layouts. A unique page in another sidecar's
    /// folder is still the wrong page if the selected volume's folder is missing.
    private struct PageImageIndex {
        let byName: [String: [URL]]
        let volumePrefixes: [String]

        init(root: URL) {
            let files = allFiles(in: root)
            byName = Dictionary(grouping: files, by: \.lastPathComponent)
            volumePrefixes = files.filter { $0.pathExtension.lowercased() == mokuroExtension }
                .map { $0.deletingPathExtension().path(percentEncoded: false).lowercased() + "/" }
        }

        func match(_ path: String) -> URL? {
            guard let name = path.split(separator: "/").last, let files = byName[String(name)] else { return nil }
            let tails = files.filter { $0.path(percentEncoded: false).hasSuffix("/" + path) }
            let matches = tails.isEmpty ? files : tails
            guard matches.count == 1, let file = matches.first else { return nil }
            let candidate = file.path(percentEncoded: false).lowercased()
            return volumePrefixes.contains(where: { candidate.hasPrefix($0) }) ? nil : file
        }
    }

    /// Try the matching volume folder first, then explicit paths relative to the sidecar.
    /// A fallback search must stay inside the known volume and identify a single file.
    private static func locatePageImage(_ imgPath: String, roots: [URL], searchRoot: URL,
                                        fallbackIndex: inout PageImageIndex?) -> URL? {
        for root in roots {
            if let exact = resolveWithin(base: root, relativePath: imgPath), isFile(exact) {
                return exact
            }
        }

        let normalized = imgPath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        let trimmed = normalized.hasPrefix("/") ? String(normalized.drop { $0 == "/" }) : normalized
        guard !trimmed.isEmpty else { return nil }

        if fallbackIndex == nil { fallbackIndex = PageImageIndex(root: searchRoot) }
        return fallbackIndex?.match(trimmed)
    }

    /// Resolves `relativePath` against `base`, returning nil if it escapes `base`.
    private static func resolveWithin(base: URL, relativePath: String) -> URL? {
        let cleaned = relativePath.replacingOccurrences(of: "\\", with: "/")
        let resolved = base.appendingPathComponent(cleaned).standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = base.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        let resolvedPath = resolved.path(percentEncoded: false)
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        if resolvedPath == rootPath || resolvedPath.hasPrefix(prefix) {
            return resolved
        }
        return nil
    }

    /// Returns a destination basename for `originalName` not already used in `taken`. Flattening
    /// to basenames can collide when a source nests images in differently-named subfolders; a
    /// numeric suffix keeps every page distinct — matching Android's `uniqueBasename`.
    private static func uniqueBasename(_ originalName: String, taken: Set<String>) -> String {
        if !taken.contains(originalName.lowercased()) { return originalName }
        let url = URL(fileURLWithPath: originalName)
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        var index = 1
        while taken.contains("\(stem)-\(index)\(suffix)".lowercased()) { index += 1 }
        return "\(stem)-\(index)\(suffix)"
    }

    // MARK: - Filesystem walk helpers

    /// All regular files under `root` (recursive), skipping hidden files.
    private static func allFiles(in root: URL) -> [URL] {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var files: [URL] = []
        for case let url as URL in enumerator {
            if isFile(url) {
                files.append(url)
            }
        }
        return files
    }

    private static func isFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    /// Number of path separators between `url` and `root` — i.e. nesting depth.
    private static func relativeDepth(of url: URL, under root: URL) -> Int {
        let rootComponents = root.standardizedFileURL.pathComponents
        let urlComponents = url.standardizedFileURL.pathComponents
        guard urlComponents.count > rootComponents.count else { return 0 }
        // Components below root, minus the file name itself.
        return urlComponents.count - rootComponents.count - 1
    }

    // MARK: - Title sanitization

    /// Shared by EPUB and mokuro imports. Replace leading dots to keep books visible.
    static func sanitizeFileName(_ string: String) -> String {
        let cleaned = string
            .components(separatedBy: CharacterSet(charactersIn: "\\/:*?\"<>|").union(.newlines).union(.controlCharacters))
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let dots = cleaned.prefix(while: { $0 == "." }).count
        return String(repeating: "_", count: dots) + cleaned.dropFirst(dots)
    }
}

private extension String {
    /// Kotlin `String.ifBlank { null }`: nil if empty or all-whitespace.
    nonisolated var nonBlank: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}
