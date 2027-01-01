// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import UIKit
import XCTest
import ViewerCore
@testable import Sui_Manga

nonisolated final class VideoTranslationPopupTests: XCTestCase {
    @MainActor func testHistoryShowsOnlyTheCurrentCuesSavedTranslation() throws {
        let srt = """
        1
        00:00:00,000 --> 00:00:02,000
        こんにちは。

        2
        00:00:02,000 --> 00:00:04,000
        こんにちは。
        """
        let track = try SubtitleTrack(data: Data(srt.utf8), filename: "history.srt")
        let first = track.cues[0], second = track.cues[1]
        let lesson = "Hi **there**.\n| Word | Meaning |\n|---|---|\n| こんにちは | hello |\nGrammar: Notes"
        let page = try XCTUnwrap(VideoTranslationPage(movieID: "test", track: track, visible: [second],
            translations: [first.id: lesson], pausedAt: 3))
        let previews = StudyWindowPreviews()
        let saved = [first.id: "Older translation", second.id: "Hello!"]
        XCTAssertEqual(previews.text(for: page.recent[0], saved: saved), "Hi there.")
        XCTAssertNil(previews.text(for: page.recent[1], saved: [:]))
        XCTAssertEqual(previews.text(for: page.recent[1], saved: saved), "Hello!")
        XCTAssertEqual(previews.text(for: page.recent[1], saved: [second.id: "Hi!"]), "Hi!")
        XCTAssertEqual(previews.text(for: page.recent[1], saved: [second.id: "Hello!\nHow are you?\n**Grammar:** Notes"]),
                       "Hello!\nHow are you?")
        XCTAssertNil(previews.text(for: page.recent[1], saved: [second.id: "Grammar: Notes"]))
        XCTAssertEqual(page.recent[0].markdown, lesson, "History must leave the full lesson intact")
    }

    @MainActor func testMultilineCaptionDoesNotShrinkTabletLessonOrMoveCloseTarget() throws {
        let track = try SubtitleTrack(data: Data("1\n00:00:00,000 --> 00:00:02,000\n（話者）\nこんにちは。".utf8),
                                      filename: "lines.srt")
        let page = try XCTUnwrap(VideoTranslationPage(movieID: "test", track: track, visible: track.cues,
                                                       translations: [:], pausedAt: 1, buttonOffset: 195))
        let viewport = CGSize(width: 1133, height: 700)
        var original: CGRect?
        for height: CGFloat in [54, 115, 180, 54] {
            let frame = CGRect(x: 10, y: 560 - height, width: 1113, height: height)
            let close = try XCTUnwrap(page.closeButton(in: frame))
            XCTAssertEqual(close.maxY, 560)
            XCTAssertEqual(close.midX, frame.midX + 195)
            let card = VideoTranslationPage.cardFrame(available: viewport, style: .init(), avoiding: close)
            XCTAssertGreaterThan(card.height, viewport.height * 0.68)
            XCTAssertLessThanOrEqual(card.maxY + VideoCaptionLayout.gap, close.minY)
            if let original { XCTAssertEqual(card, original) }
            original = card
        }
    }
}

nonisolated final class StudyWordLookupTests: XCTestCase {
    #if SEIUN_MAC_BUILD
    func testStudySplitClampsDragsWithoutLosingThePreferredRatio() {
        let split = StudySplitLayout(height: 1024, fraction: StudySplitLayout.defaultFraction)
        XCTAssertEqual(split.lesson, 640, accuracy: 0.01)
        XCTAssertEqual(split.moved(by: 120), 760, accuracy: 0.01)
        XCTAssertEqual(split.moved(by: -900), 100)
        XCTAssertEqual(split.moved(by: 900), 900)
        let saved = split.moved(by: -230) / split.available
        for height: CGFloat in [0, 20, 120, 340, 1000, 2200] {
            let resized = StudySplitLayout(height: height, fraction: saved)
            XCTAssertEqual(resized.lesson, resized.available * 0.41, accuracy: 0.01)
            XCTAssertGreaterThanOrEqual(resized.moved(by: -9999), 0)
            XCTAssertLessThanOrEqual(resized.moved(by: 9999) + resized.divider, height)
        }
        let tiny = StudySplitLayout(height: 100, fraction: 0.95)
        XCTAssertEqual(tiny.moved(by: -10), tiny.lesson - 10)
        for invalid in [Double.nan, .infinity, -1, 0, 1.5] {
            XCTAssertEqual(StudySplitLayout(height: 1024, fraction: invalid).lesson, split.lesson)
        }
    }

    @MainActor func testStudySplitKeepsLessonAndHistoryIndependent() async throws {
        let suite = "StudySplit-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        defaults.set(true, forKey: "videoStudyWindowPreviousTranslations")
        defaults.set(0.55, forKey: "videoStudyWindowLessonFraction")
        let movie = LocalMovie(id: "movie", title: "Test", bookmark: Data(), addedAt: Date())
        let library = VideoLibraryStore(directory: root)
        let playback = VideoPlaybackController()
        let config = UserConfig()
        let srt = (1...9).map { i in
            "\(i)\n00:00:0\(i),000 --> 00:00:0\(i),900\n字幕\(i)"
        }.joined(separator: "\n\n")
        let track = try SubtitleTrack(data: Data(srt.utf8), filename: "ja.srt")
        var translations = Dictionary(uniqueKeysWithValues: track.cues.map { ($0.id, "Short line") })
        translations[track.cues[7].id] = "Long lesson\n\n" + String(repeating: "Grammar notes. ", count: 320)
        func panel(_ second: Double) throws -> some View {
            let page = try XCTUnwrap(VideoTranslationPage(movieID: movie.id, track: track, visible: track.active(at: second),
                                                         translations: translations, pausedAt: second))
            return VideoTranslationPanel(page: page, playback: playback, library: library, movie: movie,
                captionFrame: .zero, close: {}, play: { _ in }, pin: .constant(nil), config: config)
                .defaultAppStorage(defaults).dynamicTypeSize(.large)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let parent = UIViewController()
        window.rootViewController = parent
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        let host = try UIHostingController(rootView: panel(8.5))
        parent.addChild(host)
        parent.view.addSubview(host.view)
        host.didMove(toParent: parent)
        host.view.frame = CGRect(x: 0, y: 0, width: 960, height: 520)
        func frame(_ scroll: UIScrollView) -> CGRect { scroll.convert(scroll.bounds, to: host.view) }
        func panes(_ view: UIView) -> [UIScrollView] {
            if let scroll = view as? UIScrollView, !(scroll is UITextView),
               frame(scroll).minX > 180, frame(scroll).width > 400 { return [scroll] }
            return view.subviews.flatMap { panes($0) }
        }
        func visiblePanes(_ count: Int, longLesson: Bool = false) async throws -> [UIScrollView] {
            var previous: [CGRect] = []
            for _ in 0..<40 {
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
                let found = panes(host.view).sorted { frame($0).minY < frame($1).minY }
                let frames = found.map { frame($0) }
                if found.count == count, let first = found.first,
                   found.allSatisfy({ $0.bounds.height > 0 && $0.contentSize.height > 0 }),
                   (first.contentSize.height > first.bounds.height) == longLesson, frames == previous {
                    return found
                }
                previous = frames
            }
            XCTFail("Expected \(count) stable panes for a \(longLesson ? "long" : "short") lesson, found \(previous)")
            throw CocoaError(.coderInvalidValue)
        }
        let pair = try await visiblePanes(2, longLesson: true)
        let top = pair[0], bottom = pair[1]
        let start = frame(bottom).minY
        let totalHeight = frame(bottom).maxY - frame(top).minY
        XCTAssertEqual(top.bounds.height / (top.bounds.height + bottom.bounds.height), 0.55, accuracy: 0.01)
        XCTAssertGreaterThan(top.contentSize.height, top.bounds.height + 60)
        XCTAssertGreaterThan(bottom.contentSize.height, bottom.bounds.height + 60)
        bottom.contentOffset.y = 50
        XCTAssertEqual(top.contentOffset.y, 0, accuracy: 1)
        top.contentOffset.y = 60
        XCTAssertEqual(bottom.contentOffset.y, 50, accuracy: 1)
        for time in [9.5, 1.5, 8.5] {
            host.rootView = try panel(time)
            let next = try await visiblePanes(2, longLesson: time == 8.5)
            XCTAssertEqual(frame(next[1]).minY, start, accuracy: 1)
            XCTAssertEqual(next[0].contentOffset.y, 0, accuracy: 1)
            XCTAssertEqual(next[0].contentSize.height > next[0].bounds.height, time == 8.5)
        }
        defaults.set(false, forKey: "videoStudyWindowPreviousTranslations")
        host.rootView = try panel(9.5)
        let single = try await visiblePanes(1)
        XCTAssertEqual(single[0].bounds.height, totalHeight, accuracy: 1)
    }

    @MainActor func testShortStudyHistoryStaysVisibleWhenWindowExpands() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = LocalMovie(id: "movie", title: "Test", bookmark: Data(), addedAt: Date())
        let srt = (1...4).map { i in
            "\(i)\n00:00:0\(i),000 --> 00:00:0\(i+1),000\n字幕\(i)"
        }.joined(separator: "\n\n")
        let track = try SubtitleTrack(data: Data(srt.utf8), filename: "ja.srt")
        let page = try XCTUnwrap(VideoTranslationPage(movieID: movie.id, track: track, visible: track.active(at: 4.5),
                                                     translations: [:], pausedAt: 4.5))
        let pin = try XCTUnwrap(StudyWindowPin(page: page, index: 2))
        let panel = VideoTranslationPanel(page: page, playback: VideoPlaybackController(),
            library: VideoLibraryStore(directory: root), movie: movie, captionFrame: .zero,
            close: {}, play: { _ in }, pin: .constant(pin), config: UserConfig())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let parent = UIViewController()
        window.rootViewController = parent
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        let host = UIHostingController(rootView: panel.dynamicTypeSize(.large))
        parent.addChild(host)
        parent.view.addSubview(host.view)
        host.didMove(toParent: parent)
        // Only the left column has a narrow vertical scroll view. The lesson
        // and its text views are in the wider right column.
        func history(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.bounds.width > 100, scroll.bounds.width < 400,
               scroll.convert(scroll.bounds, to: host.view).midX < 400,
               scroll.contentSize.height >= 4 * 44 { return scroll }
            return view.subviews.lazy.compactMap { history($0) }.first
        }
        // Preserve the pin while restoring the window, as when Saved Study closes.
        // A new cue here would trigger scrollTo and hide an invalid content offset.
        for height: CGFloat in [340, 900, 340, 900] {
            host.view.frame = CGRect(x: 0, y: 0, width: 960, height: height)
            host.view.layoutIfNeeded()
            var previous: CGRect?
            var stable = 0
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(25))
                guard let scroll = history(host.view) else { continue }
                let visible = scroll.bounds
                if (visible.height > scroll.contentSize.height) == (height == 900), visible == previous {
                    stable += 1
                    if stable == 3 { break }
                } else {
                    stable = 0
                }
                previous = visible
            }
            XCTAssertEqual(stable, 3, "Scroll offset or window size did not settle")
            let scroll = try XCTUnwrap(history(host.view))
            if height == 340 {
                XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
            } else {
                XCTAssertGreaterThan(scroll.bounds.height, scroll.contentSize.height)
                XCTAssertLessThanOrEqual(scroll.bounds.minY, 1, "First subtitle is clipped")
                XCTAssertGreaterThanOrEqual(scroll.bounds.maxY + 1, scroll.contentSize.height, "Last subtitle is clipped")
            }
        }
    }

    @MainActor func testStudyWindowAcquiresKeyboardWhenActivatedAndRespectsSearchFocus() async throws {
        let movie = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let study = UIWindow(windowScene: try XCTUnwrap(movie.windowScene))
        study.rootViewController = UIViewController()
        study.isHidden = false
        defer { study.isHidden = true; movie.makeKey() }
        movie.makeKey()
        let keys = VideoPlayerKeyCommands.KeyView()
        keys.enabled = true
        study.addSubview(keys)
        XCTAssertNil(keys.keyCommands)
        study.makeKey()
        XCTAssertTrue(keys.isFirstResponder)
        XCTAssertNotNil(keys.keyCommands)
        let caption = UITextView()
        caption.text = "学校"
        caption.isEditable = false
        caption.isSelectable = true
        study.addSubview(caption)
        XCTAssertTrue(caption.becomeFirstResponder())
        caption.selectedRange = NSRange(location: 0, length: 1)
        keys.updateFocus()
        XCTAssertTrue(caption.isFirstResponder)
        caption.selectedRange = NSRange(location: 0, length: 0)
        keys.updateFocus()
        XCTAssertTrue(keys.isFirstResponder)
        let search = UITextField()
        // Exercise real responder transfer without starting the system keyboard
        // animation in a window we are about to discard.
        search.inputView = UIView()
        study.addSubview(search)
        XCTAssertTrue(search.becomeFirstResponder())
        defer { search.resignFirstResponder() }
        keys.updateFocus()
        XCTAssertTrue(search.isFirstResponder)
        XCTAssertFalse(keys.isFirstResponder)
        movie.makeKey()
        XCTAssertNil(keys.keyCommands)
        keys.removeFromSuperview()
        study.makeKey()
        XCTAssertFalse(keys.isFirstResponder)
        study.endEditing(true)
        search.removeFromSuperview()
        caption.removeFromSuperview()
        study.isHidden = true
        movie.makeKey()
        study.rootViewController = nil
        await Task.yield()
    }

    @MainActor func testHiddenMovieDisablesTransportButKeepsStudyNavigation() throws {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let keys = VideoPlayerKeyCommands.KeyView()
        var steps: [Int] = [], transport: [Int] = [], escapes = 0
        keys.enabled = true
        keys.translationClose = { escapes += 1 }
        keys.translationPlay = { transport.append(0) }
        keys.seek = { transport.append($0) }
        keys.previousSubtitle = { transport.append(-2) }
        keys.windowStep = { steps.append($0) }
        window.addSubview(keys)
        defer { keys.removeFromSuperview() }
        let commands = try XCTUnwrap(keys.keyCommands)
        XCTAssertFalse(commands.contains { $0.input == " " })
        let inputs = [UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow, "b", "\r", "\n", "\u{3}"]
        func send(_ key: String) throws {
            let command = try XCTUnwrap(commands.first { $0.input == key })
            let action = try XCTUnwrap(command.action)
            XCTAssertTrue(UIApplication.shared.sendAction(action, to: keys, from: command, for: nil))
        }
        keys.windowTransport = false
        let reading = try XCTUnwrap(keys.keyCommands)
        XCTAssertEqual(Set(reading.compactMap(\.input)),
                       Set([UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow, "x", UIKeyCommand.inputEscape]))
        for input in inputs { try send(input) } // Previously advertised commands can still arrive.
        XCTAssertTrue(transport.isEmpty)
        for input in [UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow, UIKeyCommand.inputEscape] {
            try send(input)
        }
        XCTAssertEqual(steps, [-1, 1])
        XCTAssertEqual(escapes, 1)
        keys.windowTransport = true
        for input in inputs { try send(input) }
        XCTAssertEqual(transport, [-1, 1, -2, 0, 0, 0])
    }

    #endif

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

    #if SEIUN_MAC_BUILD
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

    #endif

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
        XCTAssertTrue(text.gestureRecognizers?.contains(where: { $0 is UIHoverGestureRecognizer }) == true)
        let saved = try XCTUnwrap(text.attributedText.attribute(.backgroundColor, at: 4, effectiveRange: nil) as? UIColor)
        let marks = [NSRange(location: 4, length: 1)]
        let preview = NSRange(location: 4, length: 2)
        let original = text.attributedText.string
        StudyWordAction.paintHover(in: text, from: nil, to: preview, saved: marks)
        XCTAssertNotEqual(text.attributedText.attribute(.backgroundColor, at: 4, effectiveRange: nil) as? UIColor, saved)
        XCTAssertNotNil(text.attributedText.attribute(.backgroundColor, at: 5, effectiveRange: nil))
        StudyWordAction.paintHover(in: text, from: preview, to: nil, saved: marks)
        XCTAssertEqual(text.attributedText.attribute(.backgroundColor, at: 4, effectiveRange: nil) as? UIColor, saved)
        XCTAssertNil(text.attributedText.attribute(.backgroundColor, at: 5, effectiveRange: nil))
        XCTAssertEqual(text.attributedText.string, original)
        // Let TextKit finish invalidating its layout after the attribute
        // edits, as it does between two successive pointer events.
        host.view.layoutIfNeeded()
        text.layoutIfNeeded()
        XCTAssertNotNil(text.textLayoutManager)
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

    @MainActor func testVocabularyRowsUseDisplayedGlyphsAndPreserveRepeatedWords() throws {
        let lesson = """
        Cross two bridges.
        | Word | Reading | Romaji | Meaning |
        |---|---|---|---|
        | **橋** | はし | hashi | bridge |
        | 橋 | きょう | kyō | arched **bridge** |
        | 渡る | わたる | wataru | cross |
        Grammar: a suggestion
        """
        let text = Furigana.tokens("𠮷 橋(はし)と橋(きょう)を渡ろう").map(\.surface).joined()
        let rows = StudyVocabulary.rows(markdown: lesson, text: text)
        XCTAssertEqual(rows.keys.sorted(), [1, 2, 3])
        XCTAssertEqual(rows[1], .init(surface: "橋", reading: "はし", meaning: "bridge", range: NSRange(location: 3, length: 1)))
        XCTAssertEqual(rows[2], .init(surface: "橋", reading: "きょう", meaning: "arched bridge", range: NSRange(location: 5, length: 1)))
        XCTAssertNil(rows[3]?.range)
        let short = "| Word | Meaning |\n|---|---|\n| 橋 | bridge |"
        let pair = try XCTUnwrap(StudyVocabulary.rows(markdown: short, text: text)[1])
        XCTAssertNil(pair.reading)
        XCTAssertEqual(pair.meaning, "bridge")
        XCTAssertTrue(StudyVocabulary.rows(markdown: lesson + "\n\n" + short, text: text).isEmpty)
        let quoted = "> | Word | Meaning |\n> |---|---|\n> | 猫 | cat |"
        XCTAssertTrue(StudyVocabulary.rows(markdown: short + "\n\n" + quoted, text: text).isEmpty)
        let cache = StudyVocabulary.Cache()
        XCTAssertEqual(cache.rows(markdown: short, text: "橋")[1]?.range?.location, 0)
        XCTAssertEqual(cache.rows(markdown: short, text: "𠮷橋")[1]?.range?.location, 2)
        XCTAssertTrue(StudyVocabulary.rows(markdown: short.replacingOccurrences(of: "Word", with: "Title"), text: text).isEmpty)
    }

    @MainActor func testVocabularyRequiresCompleteDictionaryMatchAndExportsInflectedSurface() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            DictionaryManager.shared.rebuildLookupQuery()
            try? FileManager.default.removeItem(at: root)
        }
        // Generated standard ZIP, as in UITestLookupDictionary. The importer requires
        // 32-bit entry sizes. Terms are 橋 (bridge), 渡る (cross), 行く (go), 行う (conduct).
        let archive = root.appendingPathComponent("Study.zip")
        let fixture = """
        UEsDBBQAAAAIAAAAIQB8TxDgMAAAAC8AAAAKAAAAaW5kZXguanNvbqtWKsksyUlVslIKLilNqQxJLS5R0lFKyy/K
        TSxRsjLWUSpKLcsszszPA6owVKoFAFBLAwQUAAAACAAAACEA8K3y+XQAAAC5AAAAEAAAAHRlcm1fYmFua18xLmpz
        b26LjlZ6tmPh46ZuJR2lx039jxvnQ9hAVGaqpGOoE62UXJRfXKwUC2QrAUmg+pVgxY3rHzdOh6iEqEsqykxJTwUq
        MYIqfLGw53FjP1htC4SBZGp6PlCNMbLKNrDKrseNkx83roJwkV2Rn5dSmlwCVG4C0hQLAFBLAQIUAxQAAAAIAAAA
        IQB8TxDgMAAAAC8AAAAKAAAAAAAAAAAAAACAAQAAAABpbmRleC5qc29uUEsBAhQDFAAAAAgAAAAhAPCt8vl0AAAA
        uQAAABAAAAAAAAAAAAAAAIABWAAAAHRlcm1fYmFua18xLmpzb25QSwUGAAAAAAIAAgB2AAAA+gAAAAAA
        """
        try XCTUnwrap(Data(base64Encoded: fixture, options: .ignoreUnknownCharacters)).write(to: archive)
        let name: String
        do { name = try DictionaryDownloads.importArchive(at: archive, to: root) }
        catch { return XCTFail("Study dictionary import failed: \(error)") }
        LookupEngine.shared.buildQuery(termPaths: [root.appendingPathComponent(name)], freqPaths: [], pitchPaths: [])
        let config = UserConfig()
        let text = "橋を渡ろう"
        let tokens = Furigana.tokens(text)
        let lesson = "| Word | Reading | Meaning |\n|---|---|---|\n| 橋を | はしを | bad prefix |\n| 渡る | わたる | cross |"
        let rows = StudyVocabulary.rows(markdown: lesson, text: text)
        let prefix = await StudyWordLookup.choice(in: text, row: try XCTUnwrap(rows[1]), config: config, tokens: tokens)
        XCTAssertNil(prefix)
        let choice = await StudyWordLookup.choice(in: text, row: try XCTUnwrap(rows[2]), config: config, tokens: tokens)
        let word = try XCTUnwrap(choice?.word)
        XCTAssertEqual(word, StudyWordMatch(expression: "渡る", reading: "わたる", matched: "渡ろう", offset: 2))
        let fields: [String: String]
        do { fields = try await StudyWordLookup.content(for: word, in: text, config: config) }
        catch { return XCTFail("Could not resolve the inflected word for export: \(error)") }
        XCTAssertEqual(fields["matched"], "渡ろう")
        let hover = await StudyWordLookup.hoverRange(in: text, at: 2, config: config, tokens: tokens)
        XCTAssertEqual(hover, word.displayRange(in: text))
        for (reading, verb) in [("いって", "行く"), ("おこなって", "行う")] {
            let row = StudyVocabulary.Row(surface: "行って", reading: reading, meaning: nil, range: NSRange(location: 0, length: 3))
            let homograph = await StudyWordLookup.choice(in: "行って", row: row, config: config, tokens: [])
            XCTAssertEqual(homograph?.word.expression, verb)
        }
        let unknown = StudyVocabulary.Row(surface: "渡す", reading: "わたす", meaning: nil, range: nil)
        let mismatch = await StudyWordLookup.choice(in: text, row: unknown, config: config, tokens: tokens)
        XCTAssertNil(mismatch)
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
            let row = StudyVocabulary.Row(surface: "橋", reading: reading, meaning: nil, range: word.displayRange(in: sentence))
            let clicked = await StudyWordLookup.choice(in: sentence, row: row, config: config, tokens: [])
            XCTAssertEqual(clicked?.word, word)
            XCTAssertEqual(clicked?.meaning, meaning)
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
