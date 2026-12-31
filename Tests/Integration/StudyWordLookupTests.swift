// SPDX-License-Identifier: GPL-3.0-or-later
#if SEIUN_MAC_BUILD
import SwiftUI
import UIKit
import XCTest
import ViewerCore
@testable import Sui_Manga

nonisolated final class StudyWordLookupTests: XCTestCase {
    /// A detached scene does not inherit the main library's SwiftUI environment.
    /// An environment-only UserConfig here used to terminate the entire player.
    @MainActor func testSavedStudyMountsWithoutMainWindowEnvironment() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VideoLibraryStore(directory: root)
        let playback = VideoPlaybackController()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        var appeared = false
        let saved = SavedStudyView(library: library, playback: playback, config: UserConfig())
            .onAppear { appeared = true }
        window.rootViewController = UIHostingController(rootView: saved)
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        window.layoutIfNeeded()
        for _ in 0..<40 where !appeared { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(appeared)
        XCTAssertTrue(library.studyMarks.items.isEmpty)
        XCTAssertNil(playback.movie)
    }

    @MainActor func testCourseOnlyOpensExistingLocalHTMLInsideResolvedRoot() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = directory.appendingPathComponent("Course")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let page = root.appendingPathComponent("Lesson.html")
        let outside = directory.appendingPathComponent("Outside.html")
        try Data().write(to: page)
        try Data().write(to: outside)
        let link = root.appendingPathComponent("Link.html")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertTrue(MacLessonReader.contains(page, under: root))
        XCTAssertFalse(MacLessonReader.contains(root.appendingPathComponent("Missing.html"), under: root))
        XCTAssertFalse(MacLessonReader.contains(link, under: root))
        XCTAssertFalse(MacLessonReader.contains(outside, under: root))
        var remote = try XCTUnwrap(URLComponents(url: page, resolvingAgainstBaseURL: false))
        remote.host = "example.invalid"
        XCTAssertFalse(MacLessonReader.contains(try XCTUnwrap(remote.url), under: root))
    }

    @MainActor func testLessonProcessRecoveryUsesLastAllowedPageOncePerOpen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = directory.appendingPathComponent("Start Here.html")
        let lesson = directory.appendingPathComponent("Lesson.html")
        try Data().write(to: index)
        try Data().write(to: lesson)

        var navigation = MacLessonReader.Navigation()
        XCTAssertTrue(navigation.open(index))
        navigation.committed(index, under: directory)
        navigation.committed(lesson, under: directory)
        navigation.committed(directory.appendingPathComponent("Missing.html"), under: directory)
        XCTAssertFalse(navigation.open(index), "A SwiftUI redraw must not reset an internal navigation")
        XCTAssertEqual(navigation.retry(under: directory), lesson)
        navigation.committed(lesson, under: directory)
        XCTAssertNil(navigation.retry(under: directory), "A repeatedly crashing page must stop reloading")

        XCTAssertTrue(navigation.open(lesson))
        XCTAssertEqual(navigation.retry(under: directory), lesson)
        XCTAssertTrue(navigation.open(index))
        navigation.committed(lesson, under: directory)
        try FileManager.default.removeItem(at: lesson)
        XCTAssertNil(navigation.retry(under: directory), "Validate the committed page again before reloading")
    }

    @MainActor func testMacStudyClickUsesRubyGlyphAndSkipsTrailingSpace() throws {
        let content = VideoFuriganaText(tokens: Furigana.tokens("学校(がっこう)へ\n橋(はし)を渡る\n𠮷 田"), fontSize: 26)
            .environment(\.studyWordAction, StudyWordAction(highlights: [NSRange(location: 4, length: 1)], select: { _ in }))
        let host = UIHostingController(rootView: content)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()
        func textView(in view: UIView) -> UITextView? {
            if let text = view as? UITextView { return text }
            for child in view.subviews {
                if let text = textView(in: child) { return text }
            }
            return nil
        }
        let text = try XCTUnwrap(textView(in: host.view))
        XCTAssertNotNil(text.textLayoutManager)
        XCTAssertEqual(text.text, "学校へ\n橋を渡る\n𠮷 田")
        XCTAssertNotNil(text.attributedText.attribute(.backgroundColor, at: 4, effectiveRange: nil))
        // 𠮷 occupies UTF-16 offsets 9 and 10. Neither a click on its right
        // half nor a click on the following space may select the next word.
        for index in [0, 1, 2, 4, 5, 6, 7, 9, 11, 12] {
            let start = try XCTUnwrap(text.position(from: text.beginningOfDocument, offset: index))
            let end = try XCTUnwrap(text.position(from: start, offset: index == 9 ? 2 : 1))
            let rect = text.firstRect(for: try XCTUnwrap(text.textRange(from: start, to: end)))
            for fraction: CGFloat in [0.2, 0.5, 0.8] {
                let point = CGPoint(x: rect.minX + rect.width * fraction, y: rect.midY)
                XCTAssertEqual(StudyWordAction.offset(in: text, at: point), index == 11 ? nil : index, "Hit \(point) within \(rect)")
            }
            XCTAssertNil(StudyWordAction.offset(in: text, at: CGPoint(x: text.bounds.maxX - 2, y: rect.midY)))
        }
    }

    @MainActor func testStartsUseVisibleUTF16AndSkipNonWords() {
        let displayed = Furigana.tokens("𠮷\n学校(がっこう)の図書館。").map(\.surface).joined()
        XCTAssertEqual(displayed, "𠮷\n学校の図書館。")
        XCTAssertTrue(StudyWordLookup.starts(in: displayed, at: 4).contains(3))
        XCTAssertTrue(StudyWordLookup.starts(in: displayed, at: 8).contains(6))
        for offset in [-1, 1, 2, 9, 10, Int.max] {
            XCTAssertTrue(StudyWordLookup.starts(in: displayed, at: offset).isEmpty)
        }
        XCTAssertTrue(StudyWordLookup.starts(in: "猫 犬", at: 1).isEmpty)
        XCTAssertTrue(StudyWordLookup.starts(in: "走った", at: 2).contains(0))
        XCTAssertTrue(StudyWordLookup.starts(in: "読みました", at: 4).contains(0))
        XCTAssertTrue(StudyWordLookup.starts(in: "食べないで", at: 4).contains(0))

        let verb = StudyWordMatch(expression: "食べる", reading: "たべる", matched: "食べる", offset: 2)
        let displayedVerb = "𠮷食べ（たべ）る！"
        XCTAssertEqual(verb.displayRange(in: displayedVerb), NSRange(location: 2, length: 7))
        XCTAssertEqual(verb.displayRange(in: "𠮷食べる！"), NSRange(location: 2, length: 3))
        XCTAssertTrue(verb.displayRange(in: "𠮷食べ（たべ）た！") == nil)
        XCTAssertTrue(verb.displayRange(in: "食べ") == nil)
    }

    @MainActor func testSavedReadingIsResolvedAgainWithoutChangingHomophones() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            DictionaryManager.shared.rebuildLookupQuery()
            try? FileManager.default.removeItem(at: root)
        }
        let archive = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "Terms", withExtension: "zip", subdirectory: "dictionary-ranking"))
        let name = try DictionaryDownloads.importArchive(at: archive, to: root)
        LookupEngine.shared.buildQuery(termPaths: [root.appendingPathComponent(name)], freqPaths: [], pitchPaths: [])
        let config = UserConfig()
        let sentence = "－ 橋を渡る"
        let found = await StudyWordLookup.choice(in: sentence, at: 2, config: config)
        let first = try XCTUnwrap(found?.word)
        XCTAssertEqual(first.offset, 2)
        XCTAssertEqual(first.expression, "橋")
        XCTAssertEqual(found?.meaning, first.reading == "はし" ? "bridge" : "arched bridge")
        for (reading, meaning) in [("はし", "bridge"), ("きょう", "arched bridge")] {
            let tokens = [RubyToken(surface: "－ ", reading: nil, offset: 0),
                          RubyToken(surface: "橋", reading: reading, offset: 2, isAutomaticReading: true)]
            let choice = await StudyWordLookup.choice(in: sentence, at: 2, config: config, tokens: tokens)
            let word = try XCTUnwrap(choice?.word)
            XCTAssertEqual(word.reading, reading)
            XCTAssertEqual(choice?.meaning, meaning)
            let saved = await StudyWordLookup.meaning(for: word, in: sentence, config: config)
            XCTAssertEqual(saved, meaning)
        }
        let alternate = first.reading == "はし" ? "きょう" : "はし"
        let second = StudyWordMatch(expression: "橋", reading: alternate, matched: "橋", offset: 2)
        let content = try await StudyWordLookup.content(for: second, in: sentence, config: config)
        XCTAssertEqual(content["reading"], alternate)
        XCTAssertEqual(content["glossary"]?.contains("arched bridge"), alternate == "きょう")
        for invalid in [StudyWordMatch(expression: "橋", reading: "ほか", matched: "橋", offset: 2),
                        StudyWordMatch(expression: "橋", reading: alternate, matched: "橋", offset: 3)] {
            do {
                _ = try await StudyWordLookup.content(for: invalid, in: sentence, config: config)
                XCTFail("A changed word or reading must require review")
            } catch { }
        }
    }

    @MainActor func testSavedStudyMeaningUsesPlainTextFromStructuredAndSimpleEntries() async {
        let simple = await StudyWordLookup.preview(#"["bridge","crossing"]"#)
        XCTAssertEqual(simple, "bridge · crossing")
        let structured = await StudyWordLookup.preview(#"""
            [{"type":"structured-content","content":[
              {"tag":"ul","data":{"content":"glossary"},"content":[
                {"tag":"li","content":"to cross"},{"tag":"li","content":"to pass over"}]},
              {"tag":"div","content":"Example sentence"}]}]
            """#)
        XCTAssertEqual(structured, "to cross · to pass over")
        let empty = await StudyWordLookup.preview("[]")
        XCTAssertNil(empty)
        let raw = await StudyWordLookup.preview("  Plain   meaning  ")
        XCTAssertEqual(raw, "Plain meaning")
    }

    @MainActor func testPopupFieldsUseTheInflectedSurfaceAndDoNotCarryOverAcrossCards() async throws {
        let flags = ["useAnkiConnect": true, "needsAudio": true, "compactGlossariesAnki": true]
        var entry: [String: Any] = [
            "expression": "読む", "reading": "よむ", "matched": "読んだ", "rules": ["v5m"],
            "frequencies": [["dictionary": "Rank", "frequencies": [["value": 42]]]],
            "pitches": [["dictionary": "Pitch", "pitchPositions": [1]]],
            "glossaries": [["dictionary": "First", "content": "to read"],
                           ["dictionary": "Second", "content": "to recite"]]
        ]
        let fields = try await StudyWordLookup.format(entry: entry, styles: [:], flags: flags)
        let mixed = await StudyWordLookup.preview(#"""
            [{"type":"structured-content","content":["to read",{"tag":"img","path":"read.png","title":"illustration"}]}]
            """#)
        XCTAssertEqual(mixed, "to read")
        XCTAssertEqual(fields["expression"], "読む")
        XCTAssertEqual(fields["matched"], "読んだ")
        XCTAssertTrue(fields["furiganaPlain"]?.contains("読[よ]") == true)
        XCTAssertTrue(fields["glossaryFirst"]?.contains("to read") == true)
        XCTAssertTrue(fields["glossary"]?.contains("to recite") == true)
        XCTAssertEqual(fields["selectedDictionary"], "First")
        XCTAssertEqual(fields["freqHarmonicRank"], "42")
        XCTAssertFalse(try XCTUnwrap(fields["pitchPositions"]).isEmpty)
        XCTAssertEqual(fields["audio"], "")
        entry["glossaries"] = [["dictionary": "Other", "content": "new meaning"]]
        let next = try await StudyWordLookup.format(entry: entry, styles: [:], flags: flags)
        XCTAssertEqual(next["selectedDictionary"], "Other")
        XCTAssertTrue(next["glossary"]?.contains("new meaning") == true)
        XCTAssertFalse(try XCTUnwrap(next["glossary"]).contains("to recite"))
    }
}
#endif
