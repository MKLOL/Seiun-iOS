import CHoshiDicts
import CxxStdlib
import Foundation
import XCTest
@testable import Sui_Manga

nonisolated final class DictionaryRankingParityTests: XCTestCase {
    /// Same fixture as Android's native DictionaryRankingParityTest.
    func testEqualMinimumFrequencyUsesNextDictionary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let terms = try importFixture(root, "Terms")
        let primary = try importFixture(root, "Primary")
        let secondary = try importFixture(root, "Secondary")

        var query = DictionaryQuery()
        query.add_term_dict(std.string(terms.path(percentEncoded: false)))
        query.add_freq_dict(std.string(primary.path(percentEncoded: false)))
        query.add_freq_dict(std.string(secondary.path(percentEncoded: false)))
        var deinflector = Deinflector()
        try withUnsafeMutablePointer(to: &query) { query in
            try withUnsafeMutablePointer(to: &deinflector) { deinflector in
                let lookup = Lookup(&query.pointee, &deinflector.pointee)
                let results = Array(lookup.lookup(std.string("橋を渡る"), 16, 16))
                XCTAssertEqual(results.map { cxxStringToSwift($0.term.reading) }, ["はし", "きょう"])
                XCTAssertTrue(results.allSatisfy { cxxStringToSwift($0.matched) == "橋" })
                let term = try XCTUnwrap(results.first { cxxStringToSwift($0.term.reading) == "はし" })
                let frequency = try XCTUnwrap(Array(term.term.frequencies)
                    .first { cxxStringToSwift($0.dict_name) == "Primary" })
                XCTAssertEqual(Array(frequency.frequencies).map(\.value).sorted(), [12, 99])
                XCTAssertEqual(Array(lookup.lookup(std.string("橋"), 1, 1)).map { cxxStringToSwift($0.term.reading) }, ["はし"])
                XCTAssertEqual(Array(lookup.lookup(std.string("はし"), 16, 16)).map { cxxStringToSwift($0.term.reading) }, ["はし"])
            }
        }
    }

    // Exercise the package's actual transform order and the popup bridge.
    private func entry(_ surface: String, _ term: String) throws -> LookupResult {
        var result = LookupResult()
        result.matched = std.string(surface)
        result.term.expression = std.string(term)
        result.deinflected = std.string(term)
        if surface != term {
            let forms = Array(Deinflector().deinflect(std.string(surface)))
            let form = try XCTUnwrap(forms.first { cxxStringToSwift($0.text) == term })
            result.trace = form.trace
        }
        return result
    }

    func testRawContextKeepsAtMostThreeUTF16UnitsWithoutHalfAKanji() {
        XCTAssertEqual(JapaneseTap.context(""), "")
        XCTAssertEqual(JapaneseTap.context("猫は"), "猫は")
        XCTAssertEqual(JapaneseTap.context("いつも公園に"), "公園に")
        XCTAssertEqual(JapaneseTap.context("前𠮷野"), "𠮷野")
        XCTAssertEqual(JapaneseTap.context("前𠮷野家"), "野家")
    }

    func testBoundaryUsesRawContextAndOnlyPromotesExistingDictionaryRows() throws {
        XCTAssertNotNil(JapaneseBoundary.shared, "The production weights must be included in the app resources")
        XCTAssertNil(JapaneseBoundary(data: Data(count: 65_535)))
        let literal = try entry("はこ", "はこ")
        let particle = try entry("は", "は")
        let hits = [literal, particle]
        var bytes = Data(count: 65_536)
        // Android feature 11 for two preceding UTF-16 symbols (kanji, に) followed by は.
        bytes[1782] = 127
        let model = try XCTUnwrap(JapaneseBoundary(data: bytes))
        let winner = try XCTUnwrap(model.select(scan: "はこれ", precedingText: "本に", top: "はこ", hits: hits))
        XCTAssertEqual(cxxStringToSwift(winner.term.expression), "は")
        XCTAssertNil(model.select(scan: "はこれ", precedingText: "", top: "はこ", hits: hits))
        XCTAssertNil(model.select(scan: "はこれ", precedingText: "本に", top: "はこ", hits: [literal]))
        let verb = try entry("見ていた", "見る")
        let stem = try entry("見", "見")
        let strongSplit = try XCTUnwrap(JapaneseBoundary(data: Data(repeating: 127, count: 65_536)))
        XCTAssertNil(strongSplit.select(scan: "見ていた", precedingText: "", top: "見ていた", hits: [verb, stem]))
        let crowded = Array(repeating: literal, count: 16)
        var queries = [String]()
        let recovered = model.select(scan: "はこれ", precedingText: "本に", top: "はこ", hits: crowded) { query in
            queries.append(query)
            return [particle]
        }
        XCTAssertEqual(queries, ["は"])
        XCTAssertEqual(cxxStringToSwift(try XCTUnwrap(recovered).matched), "は")
        bytes[1782] = 255 // signed -1 is evidence against a split
        let negative = try XCTUnwrap(JapaneseBoundary(data: bytes))
        XCTAssertNil(negative.select(scan: "はこれ", precedingText: "本に", top: "はこ", hits: hits))
    }

    func testTapShowsVerifiedHeadwordAndFormOnTheSameEntry() throws {
        for (scan, stem, term, expected, label) in [
            ("帰らなくちゃよ", "帰らなく", "帰る", "帰らなくちゃ", "〜なくちゃ"),
            ("食べなくっちゃ", "食べなく", "食べる", "食べなくっちゃ", "〜なくっちゃ"),
            ("食べなきゃいけないよ", "食べなきゃ", "食べる", "食べなきゃいけない", "〜いけない"),
            ("行かなくちゃならない", "行かなく", "行く", "行かなくちゃならない", "〜ならない"),
            ("しないでね", "しない", "する", "しないで", "〜ないで"),
            ("書かないでください", "書かない", "書く", "書かないでください", "〜ないでください"),
            ("出かけずに", "出かけず", "出かける", "出かけずに", "〜ずに"),
            ("大きくって", "大きく", "大きい", "大きくって", "〜くって"),
            ("使いにくいです", "使い", "使う", "使いにくい", "〜にくい"),
            ("食べやすかった", "食べ", "食べる", "食べやすかった", "〜かった"),
            ("見てもいいよ", "見て", "見る", "見てもいい", "〜てもいい"),
            ("飲んでほしい", "飲んで", "飲む", "飲んでほしい", "〜てほしい"),
            ("食べて欲しい", "食べて", "食べる", "食べて欲しい", "〜て欲しい"),
            ("行けばいいの", "行けば", "行く", "行けばいい", "〜ばいい"),
            ("してはいけません", "して", "する", "してはいけません", "〜てはいけません")
        ] {
            let literal = try entry(stem, stem)
            let verb = try entry(stem, term)
            let results = JapaneseTap.rank(scan, hint: nil, hits: [literal, verb]) { _ in [] }
            let top = try XCTUnwrap(results.first)
            let popup = DictionaryEntry.entryDict(from: top)
            let labels = try XCTUnwrap(popup["deinflectionTrace"] as? [[String: String]])
            XCTAssertEqual(popup["expression"] as? String, term, scan)
            XCTAssertEqual(popup["matched"] as? String, expected, scan)
            XCTAssertEqual(labels.last?["name"], label, scan)
            XCTAssertFalse(labels.last?["description"]?.isEmpty ?? true)
            XCTAssertEqual(cxxStringToSwift(results.last!.matched), stem)
            XCTAssertTrue(results.last!.trace.isEmpty)
        }
    }

    func testTapRespectsLongerConjugationsAndRefusesUnsupportedMatches() throws {
        let native = try entry("見ていた", "見る")
        let split = try entry("見", "見")
        let ranked = JapaneseTap.rank("見ていたよ", hint: "見", hits: [native, split]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(ranked[0].matched), "見ていた")
        let negative = try entry("食べない", "食べる")
        for tail in ["です", "でした", "でしょう", "でも"] {
            let results = JapaneseTap.rank("食べない" + tail, hint: nil, hits: [negative]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(results[0].matched), "食べない")
        }
        let city = try entry("しない", "しない")
        let noTrace = JapaneseTap.rank("しないで", hint: nil, hits: [city]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(noTrace[0].matched), "しない")
        let copula = try entry("です", "です")
        let past = JapaneseTap.rank("でしたよ", hint: nil, hits: []) { $0 == "です" ? [copula] : [] }
        XCTAssertEqual(cxxStringToSwift(past.first!.matched), "でした")
        XCTAssertEqual(cxxStringToSwift(past.first!.term.expression), "です")
        XCTAssertEqual(cxxStringToSwift(past.first!.trace.first!.name), "〜でした")
    }

    func testTapRequiresBothLessonAndNativeEvidenceForAmbiguousForms() throws {
        let noun = try entry("会話", "会話")
        let suru = try entry("した", "する")
        let verb = try entry("帰ろう", "帰る")
        for (scan, hint, hits, query, proof, term, label) in [
            ("会話したよ", "会話した", [noun], "した", suru, "会話", "〜する"),
            ("帰ろね", "帰ろ", [], "帰ろう", verb, "帰る", "〜う省略")
        ] {
            let unverified = JapaneseTap.rank(scan, hint: hint, hits: hits) { _ in [] }
            XCTAssertNotEqual(unverified.first.map { cxxStringToSwift($0.matched) }, hint)
            let noLesson = JapaneseTap.rank(scan, hint: nil, hits: hits) { _ in [proof] }
            XCTAssertNotEqual(noLesson.first.map { cxxStringToSwift($0.matched) }, hint)
            let ranked = JapaneseTap.rank(scan, hint: hint, hits: hits) { $0 == query ? [proof] : [] }
            let top = try XCTUnwrap(ranked.first)
            XCTAssertEqual(cxxStringToSwift(top.term.expression), term)
            XCTAssertEqual(cxxStringToSwift(top.matched), hint)
            XCTAssertTrue(top.trace.contains { cxxStringToSwift($0.name) == label })
            XCTAssertGreaterThan(top.trace.count, 1)
        }
    }

    func testClippedVolitionalRequiresAFullNativeAnalysisAtAClauseEnd() throws {
        let volitional = try entry("帰ろう", "帰る")
        let casual = JapaneseTap.rank("帰ろか", hint: nil, hits: []) { $0 == "帰ろう" ? [volitional] : [] }
        let top = try XCTUnwrap(casual.first)
        XCTAssertEqual(cxxStringToSwift(top.matched), "帰ろ")
        XCTAssertEqual(top.trace.map { cxxStringToSwift($0.name) }, ["〜う省略", "volitional"])
        let midClause = JapaneseTap.rank("帰ろうね", hint: nil, hits: []) { _ in
            XCTFail("Do not restore a vowel when it is already present")
            return []
        }
        XCTAssertTrue(midClause.isEmpty)
        let stem = try entry("食べ", "食べる")
        let polite = try entry("食べましょう", "食べる")
        let result = JapaneseTap.rank("食べましょ", hint: nil, hits: [stem]) { _ in [polite] }
        XCTAssertEqual(cxxStringToSwift(result[0].matched), "食べましょ")
        XCTAssertEqual(cxxStringToSwift(result[0].term.expression), "食べる")
    }

    func testTapSeparatesYokattaAndPromotesOnlyVerifiedSuru() throws {
        let request = try entry("聞いてよ", "聞く")
        let plain = try entry("聞いて", "聞く")
        let glad = JapaneseTap.rank("聞いてよかった", hint: nil, hits: [request]) { $0 == "聞いて" ? [plain] : [] }
        XCTAssertEqual(cxxStringToSwift(glad[0].matched), "聞いて")
        let imperative = try entry("入れてよ", "入れる")
        let kept = JapaneseTap.rank("入れてよ", hint: nil, hits: [imperative]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(kept[0].matched), "入れてよ")
        for surface in ["しない", "した", "して", "したい", "しよう"] {
            let literal = try entry(surface, surface)
            let verb = try entry(surface, "する")
            let unverified = JapaneseTap.rank(surface, hint: nil, hits: [literal]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(unverified[0].term.expression), surface)
            let blind = JapaneseTap.rank(surface, hint: nil, hits: [literal, verb]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(blind[0].term.expression), "する")
            XCTAssertFalse(blind[0].trace.isEmpty)
            let ranked = JapaneseTap.rank(surface, hint: surface, hits: [literal]) { _ in [verb] }
            XCTAssertEqual(cxxStringToSwift(ranked[0].term.expression), "する")
            XCTAssertFalse(ranked[0].trace.isEmpty)
        }
        let city = try entry("しない", "しない")
        let negative = try entry("しない", "する")
        let verb = JapaneseTap.rank("しないです", hint: nil, hits: [city, negative]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(verb[0].term.expression), "する")
    }

    func testVerbTieUsesTheCommonLemmaBeforeAddingAnEndingAndKeepsTheOtherEntry() throws {
        for (scan, surface, rare, common, expected, steps) in [
            ("行ってもいい", "行って", "行る", "行く", "行ってもいい", ["〜てもいい", "-て"]),
            ("行ってほしい", "行って", "行る", "行く", "行ってほしい", ["〜てほしい", "-て"]),
            ("行っちゃだめ", "行っちゃ", "行る", "行く", "行っちゃ", ["-ちゃ"]),
            ("くればいい", "くれば", "繰る", "来る", "くればいい", ["〜ばいい", "-ば"])
        ] {
            func verb(_ lemma: String) throws -> LookupResult {
                // くれば deinflects to the reading くる before dictionary lookup.
                var result = try entry(surface, surface == "くれば" ? "くる" : lemma)
                result.term.expression = std.string(lemma)
                return result
            }
            let hits = [try verb(rare), try verb(common)]
            for hint: String? in [nil, expected] {
                let result = JapaneseTap.rank(scan, hint: hint, hits: hits) { _ in [] }
                XCTAssertEqual(result.map { cxxStringToSwift($0.term.expression) }, [common, rare], scan)
                XCTAssertEqual(cxxStringToSwift(result[0].matched), expected)
                XCTAssertEqual(result[0].trace.map { cxxStringToSwift($0.name) }, steps)
                XCTAssertEqual(cxxStringToSwift(result[1].matched), surface)
                XCTAssertEqual(result[1].trace.map { cxxStringToSwift($0.name) }, [steps.last!])
            }
        }
    }

    func testVerbTieRequiresAnIdenticalSurfaceAndNativeTrace() throws {
        let rare = try entry("行って", "行る")
        let common = try entry("行って", "行く")
        var differentTrace = common
        differentTrace.trace = try entry("行った", "行く").trace
        for other in [try entry("行った", "行く"), differentTrace, try entry("行く", "行く")] {
            let ranked = JapaneseTap.rank("行って", hint: nil, hits: [rare, other]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(ranked[0].term.expression), "行る")
        }
        let conduct = try entry("行って", "行う")
        let ranked = JapaneseTap.rank("行って", hint: nil, hits: [conduct, common]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(ranked[0].term.expression), "行う")
    }

    func testCommonCopulasAndVerbsKeepAVerifiedDefinition() throws {
        let copula = try entry("だ", "だ")
        for top in ["んだ", "んです", "じゃない"] {
            let expression = try entry(top, top)
            let choice = JapaneseTap.rank(top, hint: nil, hits: [expression]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(choice[0].term.expression), top)
            XCTAssertEqual(cxxStringToSwift(try XCTUnwrap(choice[0].trace.first).name), "〜" + top)
        }
        for top in ["だった", "だったら", "だろう"] {
            let literal = try entry(top, top)
            let selected = JapaneseTap.rank(top, hint: nil, hits: [literal, copula]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(selected[0].term.expression), "だ")
            XCTAssertEqual(cxxStringToSwift(try XCTUnwrap(selected[0].trace.first).name), "〜" + top)
        }
        for (surface, lemma) in [("いない", "いる"), ("行った", "行く"), ("やって", "やる")] {
            let hits = [try entry(surface, surface), try entry(surface, lemma)]
            let selected = JapaneseTap.rank(surface, hint: nil, hits: hits) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(selected[0].term.expression), lemma)
            XCTAssertFalse(selected[0].trace.isEmpty)
        }
    }

    func testMangaTableRequiresCompleteAlignmentAndExactTappedStart() throws {
        let markdown = """
        | Word | Furigana | Romaji | Meaning |
        |---|---|---|---|
        | **今日** | きょう | kyō | today |
        | は | は | wa | particle |
        """
        func context(at offset: Int) throws -> MangaWordContext {
            try XCTUnwrap(MangaWordContext(message: [
                "mangaContext": ["id": "p0b1", "text": "「今\n日は」", "offset": offset]
            ]))
        }
        let first = try context(at: 1)
        XCTAssertEqual(first.alignedWord(explanation: markdown, scan: "今日は"), "今日")
        XCTAssertNil(try context(at: 3).alignedWord(explanation: markdown, scan: "日は"))
        XCTAssertNil(first.alignedWord(explanation: markdown.replacingOccurrences(of: "は", with: "を"), scan: "今日は"))
        let longer = try entry("今日は", "今日は")
        let day = try entry("今日", "今日")
        let chosen = JapaneseTap.rank("今日は", hint: "今日", hits: [longer, day]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(chosen[0].matched), "今日")
    }

    func testLegacyListUsesSourceOffsetsAndInvalidatesOnChangedExplanation() throws {
        let lesson = """
        **Word by word**
        - 友達【ともだち; tomodachi】: friend
        - に (ni): to
        - なった (natta): became
        """
        let context = try XCTUnwrap(MangaWordContext(message: [
            "mangaContext": ["id": "p0b3", "text": "友達になった！", "offset": 2]
        ]))
        XCTAssertEqual(context.alignedWord(explanation: lesson, scan: "になった"), "に")
        XCTAssertNil(context.alignedWord(explanation: lesson.replacingOccurrences(of: "友達", with: "学校"), scan: "になった"))
        let other = try XCTUnwrap(MangaWordContext(message: [
            "mangaContext": ["id": "p0b3", "text": "友達になった！", "offset": 3]
        ]))
        XCTAssertEqual(other.alignedWord(explanation: lesson, scan: "なった"), "なった")
    }

    func testAlignedParticleCanStartAFalseLongerMatch() throws {
        let particle = try entry("に", "に")
        let phrase = try entry("になった", "になる")
        let hits = [phrase, particle]
        let separated = JapaneseTap.rank("になった", hint: "に", hits: hits) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(separated[0].matched), "に")
        let preserved = JapaneseTap.rank("になった", hint: nil, hits: hits) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(preserved[0].matched), "になった")
    }

    func testLessonBackedSpokenEndingsKeepAnExplanation() throws {
        for (word, ending) in [("ねえ", "ー"), ("すごい", "っ"), ("だ", "よ"), ("読む", "な")] {
            var literal = try entry(word, word)
            if word == "読む" { literal.term.rules = std.string("v5") }
            let full = word + ending
            let chosen = JapaneseTap.rank(full, hint: full, hits: [literal]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(chosen[0].matched), full)
            XCTAssertEqual(cxxStringToSwift(chosen[0].term.expression), word)
            XCTAssertEqual(cxxStringToSwift(try XCTUnwrap(chosen[0].trace.first).name), "〜" + ending)
            let blind = JapaneseTap.rank(full, hint: nil, hits: [literal]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(blind[0].matched), ["っ", "ー"].contains(ending) ? full : word)
        }
    }

    func testFinalEmphasisRequiresACompleteScanAndKeepsTheNativeTrace() throws {
        let verb = try entry("見た", "見る")
        let clipped = JapaneseTap.rank("見たっ", hint: nil, hits: [verb]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(clipped[0].matched), "見たっ")
        XCTAssertEqual(cxxStringToSwift(clipped[0].term.expression), "見る")
        XCTAssertEqual(clipped[0].trace.map { cxxStringToSwift($0.name) }, ["〜っ", "-た"])
        let limit = JapaneseTap.rank("見たっ", scanLength: 3, hint: nil, hits: [verb]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(limit[0].matched), "見た")
        let particle = try entry("が", "が")
        let internalStop = JapaneseTap.rank("がっこう", hint: nil, hits: [particle]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(internalStop[0].matched), "が")
        var falseFriend = try entry("エリ", "エリ")
        falseFriend.term.expression = std.string("襟")
        let name = JapaneseTap.rank("エリー", hint: nil, hits: [falseFriend]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(name[0].matched), "エリ")
    }

    private func importFixture(_ root: URL, _ title: String) throws -> URL {
        let archive = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: title, withExtension: "zip", subdirectory: "dictionary-ranking"))
        let imported = try DictionaryDownloads.importArchive(at: archive, to: root)
        XCTAssertEqual(imported, title)
        return root.appendingPathComponent(title, isDirectory: true)
    }
}
