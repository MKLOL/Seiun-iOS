// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import OSLog
import ViewerCore

/// Static action names only. Never log content, vocabulary, filenames, or Anki settings.
enum MacStudyLog {
    private static let logger = Logger(subsystem: "com.ristache.seiun", category: "MacStudy")
    static func action(_ name: StaticString) {
        logger.notice("\(name.description, privacy: .public)")
    }
}

/// Review belongs to the window or saved lesson, not the short-lived subtitle row.
@MainActor @Observable final class StudyWordReview {
    struct Candidate {
        let word: StudyWordMatch
        let meaning: String?
        let subtitle: StudySubtitle
        let repairID: UUID?
    }

    private(set) var candidate: Candidate?
    struct Preview {
        let row: StudyVocabulary.Row
        let reason: String
    }
    private(set) var preview: Preview?
    var showingWord: Bool { candidate != nil || preview != nil }
    var removing: StudyMark?
    var isPresenting: Bool { showingWord || removing != nil }
    @ObservationIgnored private var lookup: Task<Void, Never>?

    func cancel() {
        lookup?.cancel()
        lookup = nil
        candidate = nil
        preview = nil
        removing = nil
    }

    func show(_ row: StudyVocabulary.Row, reason: String) {
        cancel()
        preview = Preview(row: row, reason: reason)
    }

    @discardableResult
    func begin(_ subtitle: StudySubtitle, marks: StudyMarks, row: StudyVocabulary.Row? = nil,
               resolve: @escaping @MainActor () async -> (word: StudyWordMatch, meaning: String?)?) -> Task<Void, Never> {
        cancel()
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            if let issue = subtitle.timingIssue {
                self?.lookup = nil
                if let row { self?.preview = Preview(row: row, reason: issue) }
                else { marks.notify(issue) }
                return
            }
            MacStudyLog.action("word.lookup")
            let choice = await resolve()
            guard let self, !Task.isCancelled else { return }
            self.lookup = nil
            guard let (word, meaning) = choice else {
                // A lesson can teach a phrase that is missing from the user's
                // dictionary. Show its explanation without inventing an Anki hit.
                if let row {
                    self.preview = Preview(row: row, reason: "No matching dictionary entry in this subtitle. You can still bookmark the lesson.")
                } else { marks.notify("No matching dictionary entry") }
                return
            }
            let existing = marks.queued(word, for: subtitle)
            if let existing, !existing.canRepair(using: subtitle) || marks.running {
                self.preview = Preview(row: .init(surface: word.expression, reading: word.reading,
                    meaning: meaning ?? row?.meaning, range: nil), reason: "Already in Saved study → Anki.")
                return
            }
            MacStudyLog.action("word.review")
            self.candidate = Candidate(word: word, meaning: meaning ?? row?.meaning, subtitle: subtitle, repairID: existing?.id)
        }
        lookup = task
        return task
    }
}

/// One exact subtitle, including the context that was in use when the user clicked.
/// A past line can be hours away from the playback clock. Never sample the clock here.
nonisolated struct StudySubtitle: Codable, Sendable {
    let movieID: String
    let title: String
    let fingerprint: String
    let cue: SubtitleCue
    var markdown: String?
    let delay: Double
    var duration: Double?
    var audioTrack: VideoSentenceTrack?
    let geometry: StudyFrameGeometry
    let crop: PictureCrop

    var tokens: [RubyToken] { Furigana.tokens(cue.text, readings: cue.readings ?? []) }
    var text: String { tokens.map(\.surface).joined() }
    var start: Double { max(0, cue.start + delay) }
    var frameTime: Double? {
        let end = min(cue.end + delay, duration ?? .infinity)
        guard start.isFinite, end.isFinite, end > start, end < 36_000_000 else { return nil }
        return (start + end) / 2
    }

    /// Use exactly the same clipped, padded interval for review and export.
    /// A partially visible cue can be valid even if it starts before zero.
    var exportTiming: (frame: Double, clip: SentenceAudioClip)? {
        guard let frameTime, let clip = SentenceAudioClip(videoCue: cue, delay: delay, duration: duration)
        else { return nil }
        return (frameTime, clip)
    }

    var timingIssue: String? {
        guard exportTiming == nil else { return nil }
        return frameTime == nil
            ? "Outside the movie. Adjust the subtitle delay and select the word again."
            : "Anki needs a playable clip up to 60 seconds including padding. You can still bookmark the lesson."
    }
}

nonisolated struct StudyMark: Identifiable, Codable, Sendable {
    let id: UUID
    var subtitle: StudySubtitle
    let word: StudyWordMatch?
    // Persist before sending. A lost connection or a crash after addNote must
    // not leave a possibly committed note in the next one-click batch.
    var needsReview = false
    // Legacy files inherit their original file date the first time they load.
    var createdAt: Date? = Date()

    // Never offer to rewrite a mark that may already have reached Anki.
    var timingIssue: String? { word != nil && !needsReview ? subtitle.timingIssue : nil }

    /// An early snapshot may predate the decoder reporting the duration.
    func canRepair(using replacement: StudySubtitle) -> Bool {
        guard word != nil, !needsReview else { return false }
        var original = subtitle
        if original.duration == nil { original.duration = replacement.duration }
        return original.timingIssue != nil
    }
}

/// One local file per mark. An atomic write never rewrites a film's worth of
/// lessons during playback, and a damaged file cannot erase any other marks.
@MainActor @Observable final class StudyMarks {
    private let directory: URL?
    private(set) var items: [StudyMark] = []
    private var readError: String?
    private var writeError: String?
    var storageError: String? { writeError ?? readError }
    private(set) var notice: String?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    private(set) var progress: String?
    private(set) var summary: String?
    private(set) var problems: [UUID: String] = [:]
    private(set) var stopping = false
    var running: Bool { progress != nil }

    init(root: URL?) {
        directory = root?.appendingPathComponent("StudyMarks", isDirectory: true)
        // A temporary library cannot protect queued words or pending Anki submissions across launches.
        guard let directory else {
            readError = "Saved study is unavailable. Check device storage and restart Seiun."
            return
        }
        do {
            if !FileManager.default.fileExists(atPath: directory.path) { return }
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])
            var records: [StudyMark] = []
            for file in files where file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file),
                      var item = try? JSONDecoder().decode(StudyMark.self, from: data),
                      file.lastPathComponent == filename(item.id) else {
                    readError = "Some saved study items couldn’t be read."
                    continue
                }
                if item.createdAt == nil {
                    item.createdAt = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                }
                records.append(item)
            }
            items = records.sorted {
                let lhs = $0.createdAt ?? .distantPast, rhs = $1.createdAt ?? .distantPast
                return lhs == rhs ? $0.id.uuidString < $1.id.uuidString : lhs > rhs
            }
        } catch { readError = "Couldn’t open saved study items." }
    }

    func marks(movieID: String, fingerprint: String, cueID: String) -> [StudyMark] {
        items.filter {
            $0.subtitle.movieID == movieID && $0.subtitle.fingerprint == fingerprint && $0.subtitle.cue.id == cueID
        }
    }

    func fillMissingDurations(_ duration: (String) -> Double?) {
        guard !running else { return }
        for var mark in items where mark.subtitle.duration == nil && !mark.needsReview {
            guard let length = duration(mark.subtitle.movieID), length.isFinite, length > 0 else { continue }
            mark.subtitle.duration = length
            save(mark)
        }
    }

    func fillTranslations(movieID: String, fingerprint: String, lines: [String: String]) {
        for var mark in items where mark.subtitle.movieID == movieID && mark.subtitle.fingerprint == fingerprint
            && mark.subtitle.markdown == nil {
            guard let text = lines[mark.subtitle.cue.id] else { continue }
            mark.subtitle.markdown = text
            save(mark)
        }
    }

    func notify(_ message: String) {
        noticeTask?.cancel()
        notice = message
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    func toggleLesson(_ subtitle: StudySubtitle) {
        let matches = marks(movieID: subtitle.movieID, fingerprint: subtitle.fingerprint, cueID: subtitle.cue.id)
        if let lesson = matches.first(where: { $0.word == nil }) {
            if remove(lesson) { notify("Bookmark removed") }
        } else if save(StudyMark(id: UUID(), subtitle: subtitle, word: nil)) {
            notify("Lesson bookmarked")
        }
    }

    fileprivate func queued(_ word: StudyWordMatch, for subtitle: StudySubtitle) -> StudyMark? {
        marks(movieID: subtitle.movieID, fingerprint: subtitle.fingerprint, cueID: subtitle.cue.id)
            .first { $0.word?.expression == word.expression && $0.word?.reading == word.reading }
    }

    func contains(_ word: StudyWordMatch, for subtitle: StudySubtitle) -> Bool {
        queued(word, for: subtitle) != nil
    }

    func enqueue(_ word: StudyWordMatch, for subtitle: StudySubtitle, repairID: UUID? = nil) {
        if let issue = subtitle.timingIssue { notify(issue); return }
        var subtitle = subtitle
        if subtitle.markdown == nil {
            subtitle.markdown = marks(movieID: subtitle.movieID, fingerprint: subtitle.fingerprint, cueID: subtitle.cue.id)
                .compactMap(\.subtitle.markdown).first
        }
        if let repairID {
            // Another window may have removed or corrected this entry since review.
            guard !running, var existing = queued(word, for: subtitle), existing.id == repairID,
                  existing.canRepair(using: subtitle) else {
                notify("The queue changed. Review the word again.")
                return
            }
            let prior = existing.subtitle
            let updated = StudySubtitle(movieID: prior.movieID, title: prior.title, fingerprint: prior.fingerprint,
                cue: prior.cue, markdown: prior.markdown ?? subtitle.markdown, delay: subtitle.delay,
                duration: subtitle.duration ?? prior.duration, audioTrack: prior.audioTrack ?? subtitle.audioTrack,
                geometry: prior.geometry, crop: prior.crop)
            if let issue = updated.timingIssue { notify(issue); return }
            existing.subtitle = updated
            if save(existing) {
                problems[repairID] = nil
                summary = nil
                notify("Updated the timing for \(word.expression)")
            }
        } else if contains(word, for: subtitle) {
            notify("\(word.expression) is already queued")
        } else if save(StudyMark(id: UUID(), subtitle: subtitle, word: word)) {
            summary = nil
            notify("Queued \(word.expression) for Anki")
        }
    }

    private func filename(_ id: UUID) -> String { id.uuidString + ".json" }

    @discardableResult private func save(_ item: StudyMark) -> Bool {
        guard let directory else {
            if let readError { notify(readError) }
            return false
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent(filename(item.id))
            try JSONEncoder().encode(item).write(to: file, options: .atomic)
            writeError = nil
            if let i = items.firstIndex(where: { $0.id == item.id }) { items[i] = item }
            else { items.insert(item, at: 0) }
            return true
        } catch {
            writeError = "Couldn’t save a study item. Check available storage."
            notify("Couldn’t save this study item")
            return false
        }
    }

    @discardableResult func remove(_ item: StudyMark) -> Bool {
        guard !running || item.word == nil, items.contains(where: { $0.id == item.id }) else { return false }
        return erase(item)
    }

    private func erase(_ item: StudyMark) -> Bool {
        guard let directory else { return false }
        do {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(filename(item.id)))
            writeError = nil
            items.removeAll { $0.id == item.id }
            problems[item.id] = nil
            return true
        } catch {
            writeError = "Couldn’t remove a saved study item."
            notify("Couldn’t remove this study item")
            return false
        }
    }

    func allowRetry(_ item: StudyMark) {
        guard !running, var mark = items.first(where: { $0.id == item.id }), mark.needsReview else { return }
        mark.needsReview = false
        if save(mark) { problems[item.id] = nil; summary = nil }
    }

    var readyIDs: Set<UUID> {
        Set(items.lazy.filter { $0.word != nil && !$0.needsReview && $0.subtitle.exportTiming != nil }.map(\.id))
    }
    var readyCount: Int { readyIDs.count }

    // The durable review flag prevents duplicate sends after a crash. While a
    // request is pending, its checkbox must survive redraws in both windows.
    private(set) var sendingID: UUID?
    var selectionIDs: Set<UUID> {
        var ids = readyIDs
        if let sendingID { ids.insert(sendingID) }
        return ids
    }

    @ObservationIgnored private var preparation: Task<SendCard, Error>?

    func stop() {
        guard running else { return }
        stopping = true
        preparation?.cancel()
    }

    /// Preparation cannot send a note. The returned closure is invoked only
    /// after the pending flag is durable and the playback/destination check passes.
    typealias SendCard = @MainActor () async -> MinedCard
    func runBatch(only selected: Set<UUID>, while allowed: () -> Bool,
                  prepare: @escaping @MainActor (StudyMark, StudyWordMatch) async throws -> SendCard) async {
        guard directory != nil, !running, allowed() else { return }
        let included = selected.intersection(readyIDs)
        let pending = items.reversed().map(\.id).filter(included.contains)
        guard !pending.isEmpty else { return }
        summary = nil
        stopping = false
        var added = 0, missingWordAudio = 0
        defer {
            progress = nil
            stopping = false
            let left = items.filter { $0.word != nil }.count
            summary = "Added \(added) of \(pending.count) selected to Anki. \(left) still in queue."
                + (missingWordAudio > 0 ? " \(missingWordAudio) without word pronunciation." : "")
        }
        for (index, id) in pending.enumerated() {
            guard !stopping, !Task.isCancelled, allowed() else { break }
            guard let current = items.first(where: { $0.id == id }), let word = current.word else { continue }
            progress = "\(index + 1) of \(pending.count) · \(word.expression)"
            problems[id] = nil
            do {
                // Cancel extraction immediately on playback, but always wait for a
                // committed request to return before deciding what stays queued.
                let task = Task { try await prepare(current, word) }
                preparation = task
                defer { preparation = nil }
                let send = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                guard !stopping, !Task.isCancelled, allowed() else { break }
                // A lesson may have finished translating during media extraction.
                guard var item = items.first(where: { $0.id == id }) else { continue }
                sendingID = id
                defer { sendingID = nil }
                item.needsReview = true
                guard save(item) else { break }
                let result = await send()
                if result.added {
                    added += 1
                    if result.lacksAudio { missingWordAudio += 1 }
                    guard erase(item) else { break }
                } else if !result.studySubmissionUncertain {
                    // Keep translations that arrived while Anki was responding.
                    guard var item = items.first(where: { $0.id == id }) else { continue }
                    item.needsReview = false
                    guard save(item) else { break }
                    if !stopping, !Task.isCancelled, result.studyMediaFailed || allowed() {
                        problems[item.id] = result.pictureFailed ? "Anki couldn’t store the screenshot."
                            : "Card not added. Check the connection, media fields and duplicates."
                    }
                } else {
                    problems[item.id] = "Anki didn’t confirm this card. Check your deck before retrying."
                }
            } catch {
                if !stopping, !Task.isCancelled, allowed(), !(error is CancellationError) { problems[id] = error.localizedDescription }
            }
        }
    }
}
