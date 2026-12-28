//
//  AiChatHistoryStore.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Reads and writes the per-manga ChatGPT history (`ai_chat_log.json`, stored in the book's
//  directory alongside `bookmark.json` etc.). Ported from Android
//  features/ai/AiChatHistoryStore.kt. Standalone (not on the shared `BookStorage`) so the ChatGPT
//  fork addition never touches upstream files.
//
//  Both local replies and Book Sync persist sidecar JSON on the main actor. This
//  makes the load-modify-write append naturally serial — the main actor is a serial executor, so
//  two appends finishing close together can't interleave and clobber an entry. Writes are atomic
//  (temp file + rename), and entries are deduped by content (bubbleText + timestampSeconds +
//  response) mirroring the Android sync content key, so re-pulling a synced entry or retrying never
//  produces a duplicate.
//

import Foundation

@MainActor
final class AiChatHistoryStore {
    static let shared = AiChatHistoryStore()

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        // Base64 contains many slashes. Leaving them literal keeps large
        // screenshots on JSONDecoder's unescaped string path on the next read.
        e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        return e
    }()

    init() {}

    /// The book's chat history, or an empty log if there is none yet / it cannot be read.
    func load(folder: String) -> AiChatLog {
        Self.loadWithStatus(logURL(folder: folder)).log
    }

    /// Display reads never write a snapshot back. Serialize their decoding so
    /// rapidly reopening history cannot hold several large screenshot logs.
    private actor DisplayReader {
        func read(_ url: URL?) -> AiChatLog? {
            guard !Task.isCancelled else { return nil }
            let log = AiChatHistoryStore.loadWithStatus(url).log
            return Task.isCancelled ? nil : log
        }
    }
    private let displayReader = DisplayReader()

    func loadForDisplay(folder: String) async -> AiChatLog? {
        await displayReader.read(logURL(folder: folder))
    }

    private nonisolated static func loadWithStatus(_ url: URL?) -> (log: AiChatLog, unreadable: Bool) {
        guard let url,
              FileManager.default.fileExists(atPath: url.path(percentEncoded: false)),
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return (AiChatLog(), false)
        }
        if let log = try? JSONDecoder().decode(AiChatLog.self, from: data) {
            return (log, false)
        }
        return (AiChatLog(), true)
    }

    /// Appends `entry` to the book's history (newest last) and returns the updated log plus whether
    /// the entry was actually added. A content duplicate (same bubbleText + timestampSeconds +
    /// response) is a no-op (`added == false`) that returns the existing log unchanged.
    @discardableResult
    func append(_ entry: AiChatEntry, folder: String) -> (log: AiChatLog, added: Bool) {
        let (existing, unreadable) = Self.loadWithStatus(logURL(folder: folder))
        if existing.entries.contains(where: { Self.matchesEntry($0, entry) }) {
            return (existing, false)
        }
        if unreadable {
            preserveUnreadableLog(folder: folder)
        }
        let updated = AiChatLog(entries: existing.entries + [entry])
        save(updated, folder: folder)
        return (updated, true)
    }

    /// A log that exists but cannot be decoded reads as empty. Saving the new one-entry history
    /// over it would discard everything it still holds, so the file is kept beside the new log.
    private func preserveUnreadableLog(folder: String) {
        guard let url = logURL(folder: folder) else { return }
        let kept = url.deletingLastPathComponent().appendingPathComponent("\(FileNames.aiChatLog).unreadable")
        guard !FileManager.default.fileExists(atPath: kept.path(percentEncoded: false)) else { return }
        try? FileManager.default.copyItem(at: url, to: kept)
    }

    /// Content equality used for dedupe — mirrors the Android sync content key (bubble text +
    /// timestamp + response). Two devices that produced the same exchange converge on one entry.
    static func matchesEntry(_ lhs: AiChatEntry, _ rhs: AiChatEntry) -> Bool {
        lhs.bubbleText == rhs.bubbleText &&
        lhs.timestampSeconds == rhs.timestampSeconds &&
        lhs.response == rhs.response
    }

    // MARK: - Persistence

    private func save(_ log: AiChatLog, folder: String) {
        guard let bookRoot = bookRootURL(folder: folder),
              let payload = try? encoder.encode(log) else { return }
        // A reply can arrive after its book was deleted here or by another device. Saving it
        // would recreate the folder as an empty shell, which then blocks importing the book again.
        guard FileManager.default.fileExists(atPath: bookRoot.appendingPathComponent(FileNames.metadata).path(percentEncoded: false)) else { return }
        let target = bookRoot.appendingPathComponent(FileNames.aiChatLog)
        let temp = bookRoot.appendingPathComponent("\(FileNames.aiChatLog).tmp")
        // Write to a sibling temp file then atomically replace, so a crash mid-write cannot
        // truncate the real log and lose the whole accumulated history.
        do {
            try payload.write(to: temp, options: .atomic)
            if FileManager.default.fileExists(atPath: target.path(percentEncoded: false)) {
                _ = try FileManager.default.replaceItemAt(target, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: target)
            }
        } catch {
            // Fall back to an in-place atomic write; worst case is the pre-existing truncate risk
            // for this one write.
            try? payload.write(to: target, options: .atomic)
            try? FileManager.default.removeItem(at: temp)
        }
    }

    private func bookRootURL(folder: String) -> URL? {
        guard let booksDir = try? BookStorage.getBooksDirectory() else { return nil }
        return booksDir.appendingPathComponent(folder)
    }

    private func logURL(folder: String) -> URL? {
        bookRootURL(folder: folder)?.appendingPathComponent(FileNames.aiChatLog)
    }
}
