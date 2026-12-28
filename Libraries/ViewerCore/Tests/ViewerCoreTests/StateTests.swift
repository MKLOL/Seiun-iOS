import XCTest
@testable import ViewerCore

final class StateTests: XCTestCase {
    func testKeepLastSubtitleMigratesAndMergesWithoutLosingProgress() throws {
        var local = MovieState(id: "same", title: "Episode"), remote = local
        local.position = Versioned(900, date: Date(timeIntervalSince1970: 30), writer: "ipad")
        remote.keepLastSubtitle = Versioned(true, date: Date(timeIntervalSince1970: 20), writer: "mac")
        let merged = local.merged(with: remote)
        XCTAssertEqual(merged.position.value, 900)
        XCTAssertEqual(merged.keepLastSubtitle?.value, true)
        XCTAssertEqual(try JSONDecoder().decode(MovieState.self, from: JSONEncoder().encode(merged)), merged)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(local)) as! [String: Any]
        json.removeValue(forKey: "keepLastSubtitle")
        let legacy = try JSONDecoder().decode(MovieState.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(legacy.keepLastSubtitle)
        XCTAssertEqual(legacy.merged(with: local).keepLastSubtitle?.value, false)
        XCTAssertEqual(remote.merged(with: legacy).keepLastSubtitle?.value, true)
    }
    func testSubtitlePositionMigratesAndMergesIndependently() throws {
        var before = MovieState(id: "same", title: "Episode"), changed = before
        before.position = Versioned(900, date: Date(timeIntervalSince1970: 30), writer: "ipad")
        changed.subtitleInset = Versioned(80, date: Date(timeIntervalSince1970: 20), writer: "mac")
        XCTAssertEqual(before.merged(with: changed).position.value, 900)
        XCTAssertEqual(before.merged(with: changed).subtitleInset?.value, 80)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(before)) as? [String: Any])
        json.removeValue(forKey: "subtitleInset")
        var legacy = try JSONDecoder().decode(MovieState.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(legacy.subtitleInset)
        XCTAssertEqual(legacy.merged(with: before).subtitleInset?.value, 4)
        legacy.subtitleInset = Versioned(16)
        XCTAssertEqual(legacy.effectiveSubtitleInset, 4)
        legacy.subtitleInset = Versioned(16, date: Date(timeIntervalSince1970: 33), writer: "tablet")
        XCTAssertEqual(legacy.effectiveSubtitleInset, 16)
    }
    func testConcurrentSettingsAndPositionMergeWithoutLoss() throws {
        var phone = MovieState(id: "same", title: "Episode")
        var mac = phone
        phone.position = Versioned(200, date: Date(timeIntervalSince1970: 10), writer: "ipad")
        mac.delay = Versioned(-1.5, date: Date(timeIntervalSince1970: 12), writer: "mac")
        mac.speed = Versioned(0.75, date: Date(timeIntervalSince1970: 11), writer: "mac")
        let merged = phone.merged(with: mac)
        XCTAssertEqual(merged.position.value, 200)
        XCTAssertEqual(merged.delay.value, -1.5)
        XCTAssertEqual(merged.speed.value, 0.75)
        XCTAssertEqual(merged, mac.merged(with: phone))
        XCTAssertEqual(merged, merged.merged(with: phone))
        XCTAssertEqual(merged, try JSONDecoder().decode(MovieState.self, from: JSONEncoder().encode(merged)))
    }
    func testIntentionalRewindWinsOverOlderFartherPosition() {
        var a = MovieState(id: "episode", title: "Episode"), b = a
        a.position = Versioned(800, date: Date(timeIntervalSince1970: 10), writer: "a")
        b.position = Versioned(40, date: Date(timeIntervalSince1970: 20), writer: "b")
        XCTAssertEqual(a.merged(with: b).position.value, 40)
    }
    func testTimestampTieUsesWriterDeterministically() {
        let a = Versioned(1.0, date: Date(timeIntervalSince1970: 10), writer: "a")
        let b = Versioned(2.0, date: Date(timeIntervalSince1970: 10), writer: "b")
        XCTAssertEqual(a.merged(with: b), b.merged(with: a))
    }
    func testCacheKeyIncludesEpisodeSubtitleCueModelAndPrompt() {
        func key(_ movie: String = "a", _ sub: String = "s", _ cue: String = "c", _ model: String = "m", _ prompt: String = "p") -> String {
            TranslationEntry.key(movieID: movie, subtitleHash: sub, cueID: cue, model: model, prompt: prompt)
        }
        XCTAssertEqual(Set([key(), key("b"), key("a", "t"), key("a", "s", "d"), key("a", "s", "c", "n"), key("a", "s", "c", "m", "q")]).count, 6)
    }
    func testSampleFingerprintSurvivesRenameAndDetectsChanges() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("a.mkv"), b = root.appendingPathComponent("b.mkv")
        var data = Data(repeating: 42, count: 4_000_000)
        try data.write(to: a); let hash = try ContentHash.movie(at: a)
        try FileManager.default.moveItem(at: a, to: b)
        XCTAssertEqual(hash, try ContentHash.movie(at: b))
        data[data.count - 1] = 43; try data.write(to: b)
        XCTAssertNotEqual(hash, try ContentHash.movie(at: b))
    }
    func testFuriganaSuppliedReadingsAndEscaping() {
        let tokens = Furigana.tokens("江戸川(えどがわ)コナン <script>")
        XCTAssertEqual(tokens.first, RubyToken(surface: "江戸川", reading: "えどがわ", offset: 0))
        let html = Furigana.html(tokens, showReadings: true)
        XCTAssertTrue(html.contains("<rt>えどがわ</rt>"))
        XCTAssertFalse(html.contains("<script>"))
        XCTAssertFalse(Furigana.html(tokens, showReadings: false).contains("<rt>"))
        XCTAssertTrue(Furigana.tokens("日本語").contains { $0.reading != nil })
    }
    func testFuriganaPreservesTextAndUTF16Offsets() {
        for text in ["僕の名前は江戸川コナン", "食べている。\n二行目！", "😀日本語 < &", "ひらがなだけ", ""] {
            let tokens = Furigana.tokens(text)
            XCTAssertEqual(tokens.map(\.surface).joined(), text)
            for token in tokens { XCTAssertTrue((text as NSString).substring(from: token.offset).hasPrefix(token.surface)) }
        }
    }
    func testHonorificFamilyWordsUseCompoundReadings() {
        let tokens = Furigana.tokens("お父さんとお母さん、お兄ちゃん。")
        XCTAssertEqual(tokens.first?.reading, "おとうさん")
        XCTAssertTrue(tokens.contains { $0.surface == "お母さん" && $0.reading == "おかあさん" })
        XCTAssertTrue(tokens.contains { $0.surface == "お兄ちゃん" && $0.reading == "おにいちゃん" })
    }
}

final class RecoveryTests: XCTestCase {
    private struct Movie: Codable, Equatable { let id: String; let title: String }
    private struct Library: Decodable { let movies: [Lossy<Movie>]?; let states: [String: Lossy<MovieState>]? }

    func testLossyKeepsEveryReadableRecordAndDropsOnlyTheBrokenOnes() throws {
        let good = String(decoding: try JSONEncoder().encode(MovieState(id: "a", title: "A")), as: UTF8.self)
        let json = """
        {"movies":[{"id":"a","title":"A"},{"id":7},{"id":"c","title":"C"}],
         "states":{"a":\(good),"broken":{"id":"broken","title":"B","position":"not a version"}}}
        """
        let library = try JSONDecoder().decode(Library.self, from: Data(json.utf8))
        XCTAssertEqual(library.movies?.compactMap(\.value), [Movie(id: "a", title: "A"), Movie(id: "c", title: "C")])
        XCTAssertEqual(library.states?.compactMapValues(\.value).keys.sorted(), ["a"])
    }

    func testRenewedEntryOutranksAnOlderCopyEvenWhenClocksDisagree() throws {
        let track = try SubtitleTrack(data: Data("1\n00:00:01,000 --> 00:00:02,000\n日本語\n".utf8), filename: "t.srt")
        let future = Date().addingTimeInterval(3600)
        let stale = TranslationEntry(movieID: "m", subtitleHash: track.fingerprint, cue: track.cues[0], translation: "old", model: "x", prompt: "p", createdAt: future)
        let fresh = TranslationEntry(movieID: "m", subtitleHash: track.fingerprint, cue: track.cues[0], translation: "new", model: "x", prompt: "p")
        XCTAssertLessThan(fresh.createdAt, stale.createdAt)
        let renewed = fresh.renewed(after: stale.createdAt)
        XCTAssertGreaterThan(renewed.createdAt, stale.createdAt)
        XCTAssertEqual(renewed.id, fresh.id)
        XCTAssertEqual(renewed.translation, "new")
        XCTAssertEqual(renewed, try JSONDecoder().decode(TranslationEntry.self, from: JSONEncoder().encode(renewed)))
    }

}
