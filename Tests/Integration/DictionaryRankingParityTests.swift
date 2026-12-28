import CHoshiDicts
import CxxStdlib
import Foundation
import UIKit
import XCTest
@testable import Sui_Manga

nonisolated final class DictionaryRankingParityTests: XCTestCase {
    func testDictionaryStringsPreserveUTF8AndEmbeddedNuls() {
        for text in ["", "駅", "お茶\0🍵", String(repeating: "日本語", count: 256)] {
            XCTAssertEqual(cxxStringToSwift(std.string(text)), text)
        }
    }

    func testStaleDictionaryEditsCannotMoveOrDeleteReplacementRows() {
        let a = UUID(), b = UUID(), visible = [a, b]
        let last = IndexSet(integer: 1)
        XCTAssertTrue(DictionaryManager.acceptsEdit(last, destination: 2, displayed: visible, current: visible))
        XCTAssertTrue(DictionaryManager.acceptsEdit(last, displayed: visible, current: visible))
        XCTAssertFalse(DictionaryManager.acceptsEdit(last, destination: 1, displayed: visible, current: [a]))
        XCTAssertFalse(DictionaryManager.acceptsEdit(last, displayed: visible, current: [b, a]))
        XCTAssertFalse(DictionaryManager.acceptsEdit(last, displayed: visible, current: [a, UUID()]))
        XCTAssertFalse(DictionaryManager.acceptsEdit(last, destination: 3, displayed: nil, current: visible))
        XCTAssertFalse(DictionaryManager.acceptsEdit(last, destination: 0, displayed: nil, current: []))
        XCTAssertTrue(DictionaryManager.acceptsEdit(IndexSet(), destination: 0, displayed: nil, current: []))
    }

    @MainActor func testRapidMangaLookupsDiscardRemovedCardsAndStaleHighlights() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            DictionaryManager.shared.rebuildLookupQuery()
            try? FileManager.default.removeItem(at: root)
        }
        let terms = try importFixture(root, "Terms")
        LookupEngine.shared.buildQuery(termPaths: [terms], freqPaths: [], pitchPaths: [])
        let book = BookMetadata(title: "Rapid taps", cover: nil, folder: root.lastPathComponent,
                                lastAccess: .now, contentType: .mokuro)
        let reader = MangaReaderViewModel(metadata: book)
        let controller = MangaWebViewController()
        let selection = SelectionData(text: "橋を渡る", sentence: "橋を渡る", rect: CGRect(x: 20, y: 40, width: 18, height: 18))
        func tap(parent: UUID? = nil, highlight: ((Int, String) async -> Bool)? = nil) async -> Int? {
            await reader.handleTextSelection(selection, maxResults: 4, scanLength: 16, isVertical: false,
                                              isFullWidth: false, parentID: parent, highlight: highlight)
        }

        for _ in 0..<100 {
            let match = await tap()
            XCTAssertEqual(match, 1)
            XCTAssertEqual(reader.popups.count, 1)
            XCTAssertTrue(try XCTUnwrap(reader.popups.first).showPopup)
        }
        let parent = try XCTUnwrap(reader.popups.first?.id)
        _ = await tap(parent: parent)
        let child = try XCTUnwrap(reader.popups.last?.id)
        XCTAssertNotEqual(parent, child)
        _ = await tap(parent: child)
        XCTAssertEqual(reader.popups.count, 3)
        reader.dismissPopup(child, in: controller)
        XCTAssertEqual(reader.popups.map(\.id), [parent])
        XCTAssertTrue(try XCTUnwrap(reader.popups.first).clearSelection)

        // WebKit can still deliver callbacks for a removed parent while the new page
        // selection waits for its highlight. Those callbacks cannot cancel the new tap.
        let latest = await tap { _, _ in
            XCTAssertTrue(reader.popups.isEmpty)
            reader.dismissPopup(parent, in: controller)
            XCTAssertFalse(reader.closeChildPopups(of: child))
            let stale = await tap(parent: parent)
            XCTAssertNil(stale)
            return true
        }
        XCTAssertEqual(latest, 1)
        XCTAssertEqual(reader.popups.count, 1)
        XCTAssertNotEqual(reader.popups.first?.id, parent)

        let superseded = await tap { _, _ in
            _ = await tap()
            return true
        }
        XCTAssertNil(superseded)
        XCTAssertEqual(reader.popups.count, 1)
        let dismissed = await tap { _, _ in
            reader.closePopups()
            return true
        }
        XCTAssertNil(dismissed)
        XCTAssertTrue(reader.popups.isEmpty)
    }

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
        XCTAssertNil(JapaneseBoundary.fromBundledData(Data(count: 65_535)))
        XCTAssertNil(JapaneseBoundary.fromBundledData(Data(count: 65_536)))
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
            // Re-query the shorter word only when the full scan's candidate
            // list could have crowded する out. Repeating the same search cannot help.
            let standalone = JapaneseTap.rank(surface, hint: surface, hits: [literal]) { _ in
                XCTFail("Unexpected repeated native lookup"); return []
            }
            XCTAssertEqual(JapaneseTap.expression(standalone[0]), surface)
            let crowded = Array(repeating: literal, count: 16)
            let ranked = JapaneseTap.rank(surface + "よ", hint: surface, hits: crowded) { query in
                query == surface ? [verb] : []
            }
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
            ("行っちゃだめ", "行っちゃ", "行る", "行く", "行っちゃだめ", ["〜ちゃだめ", "-ちゃ"]),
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

    @MainActor func testWelcomeGlossaryStaysOutOfTheSharedQuery() {
        func dictionary(_ title: String, enabled: Bool = true) -> DictionaryInfo {
            let index = DictionaryIndex(title: title, format: 3, revision: "1", isUpdatable: false,
                                        indexUrl: "", downloadUrl: "")
            return DictionaryInfo(index: index, path: URL(fileURLWithPath: "/" + title), isEnabled: enabled)
        }
        let welcome = dictionary(TutorialManga.glossaryTitle)
        let general = dictionary("JMdict")
        let paths = DictionaryManager.termPaths([welcome, dictionary("The Bookmark Cat Glossary"),
                                                 dictionary("Off", enabled: false), general])
        XCTAssertEqual(paths.general, [general.path])
        XCTAssertEqual(paths.welcome, welcome.path)
        XCTAssertTrue(DictionaryManager.termPaths([welcome]).general.isEmpty)
        XCTAssertNil(DictionaryManager.termPaths([dictionary(TutorialManga.glossaryTitle, enabled: false)]).welcome)
    }

    @MainActor func testWelcomeGlossaryFillsGapsAndPreservesFullDictionaryMatches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appendingPathComponent("glossary.zip")
        try XCTUnwrap(NSDataAsset(name: "SeiunWelcomeGlossary")?.data).write(to: archive)
        let title = try DictionaryDownloads.importArchive(at: archive, to: root)
        let path = root.appendingPathComponent(title)
        let empty = LookupSnapshot(results: [], styles: [:])
        let offline = await WelcomeGlossary.supplement(empty, from: path, text: "単語をタップ！",
                                                       maxResults: 4, scanLength: 16)
        let first = try XCTUnwrap(offline.results.first)
        XCTAssertEqual(cxxStringToSwift(first.matched), "単語")
        XCTAssertEqual(Array(first.term.glossaries).map { cxxStringToSwift($0.dict_name) }, [title])
        let partial = LookupSnapshot(results: [try entry("単", "単")], styles: ["JMdict": "style"])
        let filled = await WelcomeGlossary.supplement(partial, from: path, text: "単語",
                                                      maxResults: 1, scanLength: 16)
        XCTAssertEqual(filled.results.map { cxxStringToSwift($0.matched) }, ["単語"])
        XCTAssertEqual(filled.styles, partial.styles)
        let full = LookupSnapshot(results: [try entry("単語", "単語")], styles: partial.styles)
        let preferred = await WelcomeGlossary.supplement(full, from: path, text: "単語をタップ！",
                                                         maxResults: 4, scanLength: 16)
        XCTAssertEqual(preferred.results.count, 1)
        XCTAssertTrue(try XCTUnwrap(preferred.results.first).term.glossaries.isEmpty)
        let limited = await WelcomeGlossary.supplement(empty, from: path, text: "単語",
                                                       maxResults: 4, scanLength: 1)
        XCTAssertTrue(limited.results.isEmpty)
    }

    func testMangaInteriorTapKeepsTheWholeTutorialWordAndRespectsScanLimits() async throws {
        let tutorial = try XCTUnwrap(MangaWordContext(message: [
            "mangaContext": ["id": "p0b2", "text": "単語をタップ！", "offset": 1]
        ]))
        let tapped = await tutorial.containingWord(scan: "語をタップ！", limit: 16)
        XCTAssertEqual(tapped?.word, "単語")
        XCTAssertEqual(tapped?.prefix, "単")

        func context(at offset: Int) throws -> MangaWordContext {
            try XCTUnwrap(MangaWordContext(message: [
                "mangaContext": ["id": "p1b0", "text": "しおりをありがとう。", "offset": offset]
            ]))
        }
        let middle = try await context(at: 1).containingWord(scan: "おりをありがとう", limit: 16)
        XCTAssertEqual(middle?.word, "しおり")
        XCTAssertEqual(middle?.prefix, "し")
        let last = try await context(at: 2).containingWord(scan: "りをありがとう", limit: 16)
        XCTAssertEqual(last?.word, "しおり")
        XCTAssertEqual(last?.prefix, "しお")
        for (offset, scan, limit) in [(0, "しおり", 16), (3, "をありがとう", 16), (1, "おれ", 16), (2, "り", 2)] {
            let candidate = try await context(at: offset).containingWord(scan: scan, limit: limit)
            XCTAssertNil(candidate)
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
        XCTAssertEqual(first.alignedWord(explanation: markdown, scan: "今日は")?.surface, "今日")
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
        XCTAssertEqual(context.alignedWord(explanation: lesson, scan: "になった")?.surface, "に")
        XCTAssertNil(context.alignedWord(explanation: lesson.replacingOccurrences(of: "友達", with: "学校"), scan: "になった"))
        let other = try XCTUnwrap(MangaWordContext(message: [
            "mangaContext": ["id": "p0b3", "text": "友達になった！", "offset": 3]
        ]))
        XCTAssertEqual(other.alignedWord(explanation: lesson, scan: "なった")?.surface, "なった")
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
            let literal = try word == "読む" ? tagged(word, "v5m") : entry(word, word)
            let full = word + ending
            let chosen = JapaneseTap.rank(full, hint: full, hits: [literal]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(chosen[0].matched), full)
            XCTAssertEqual(cxxStringToSwift(chosen[0].term.expression), word)
            XCTAssertEqual(cxxStringToSwift(try XCTUnwrap(chosen[0].trace.first).name), ending == "な" ? "禁止のな" : "〜" + ending)
            let blind = JapaneseTap.rank(full, hint: nil, hits: [literal]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(blind[0].matched), ending == "な" ? word : full)
            if ending == "よ" {
                XCTAssertEqual(blind[0].trace.map { cxxStringToSwift($0.name) }, ["だ＋よ"])
            }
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
        // Katakana that may be part of a name must not be turned into a
        // lengthened common word or a fabricated dictionary definition.
        var falseFriend = try entry("ミリ", "ミリ")
        falseFriend.term.expression = std.string("粍")
        let name = JapaneseTap.rank("ミリー", hint: nil, hits: [falseFriend]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(name[0].matched), "ミリ")
        let elly = JapaneseTap.rank("エリー", hint: nil, hits: [try entry("エリ", "エリ")]) { _ in [] }
        XCTAssertEqual(JapaneseTap.matched(elly[0]), "エリ")
        XCTAssertTrue(elly[0].trace.isEmpty)
    }

    private func tagged(_ word: String, _ tags: String) throws -> LookupResult {
        var row = try entry(word, word)
        var glossary = GlossaryEntry()
        glossary.definition_tags = std.string(tags)
        row.term.glossaries.push_back(glossary)
        return row
    }

    func testDictionaryVerbalNounPreservesNestedConjugation() throws {
        let noun = try tagged("心配", "n vs adj-na")
        let negative = try entry("しない", "する")
        var queries: [String] = []
        let tap = JapaneseTap.rank("心配しないでください", hint: nil, hits: [noun]) { query in
            queries.append(query)
            return [negative]
        }
        let top = try XCTUnwrap(tap.first)
        XCTAssertEqual(queries, ["しないでください"])
        XCTAssertEqual(cxxStringToSwift(top.term.expression), "心配")
        XCTAssertEqual(cxxStringToSwift(top.matched), "心配しないでください")
        XCTAssertEqual(top.trace.map { cxxStringToSwift($0.name) }, ["〜ないでください", "negative", "〜する"])
    }

    func testVerbalNounRequiresExactTagAndLeadingVerbAnalysis() throws {
        for tags in ["vs-i", "n", "adj-na"] {
            let noun = try tagged("会話", tags)
            let tap = JapaneseTap.rank("会話した", hint: nil, hits: [noun]) { _ in
                XCTFail("Do not probe without a dictionary vs sense")
                return []
            }
            XCTAssertEqual(cxxStringToSwift(tap[0].matched), "会話")
        }
        let word = try tagged("会話", "vs")
        let unrelated = try entry("したい", "したい")
        let verb = try entry("した", "する")
        let tap = JapaneseTap.rank("会話したい", hint: nil, hits: [word]) { _ in [unrelated, verb] }
        XCTAssertEqual(cxxStringToSwift(tap[0].matched), "会話")
    }

    func testCompoundVerbsPreserveBothNativeTransforms() throws {
        let noun = try entry("読み", "読み")
        let stem = try entry("読み", "読む")
        let past = try entry("始めた", "始める")
        let tap = JapaneseTap.rank("読み始めたよ", hint: nil, hits: [noun, stem]) { $0 == "始めたよ" ? [past] : [] }
        XCTAssertEqual(cxxStringToSwift(tap[0].matched), "読み始めた")
        XCTAssertEqual(cxxStringToSwift(tap[0].term.expression), "読む")
        XCTAssertEqual(tap[0].trace.map { cxxStringToSwift($0.name) }, ["-た", "〜始める", "continuative"])
        let unsupported = JapaneseTap.rank("読み始めた", hint: nil, hits: [noun, stem]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(unsupported[0].matched), "読み")
    }

    func testExplanatoryNPreservesProgressiveVerbInsteadOfNegating() throws {
        let verb = try entry("読んでん", "読む")
        let tap = JapaneseTap.rank("読んでんだよ", hint: nil, hits: [verb]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(tap[0].matched), "読んでんだ")
        XCTAssertEqual(tap[0].trace.map { cxxStringToSwift($0.name) }, ["〜んだ", "-いる", "-て"])
        let noun = try entry("読んでん", "読んでん")
        let unrelated = JapaneseTap.rank("読んでんだよ", hint: nil, hits: [noun]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(unrelated[0].matched), "読んでん")
    }

    func testNativeTagAndFollowingScriptGateAdjectivesAndConcessives() throws {
        let adjective = try tagged("静か", "adj-na")
        let noun = try tagged("静か", "n")
        let verb = try entry("読んで", "読む")
        for (scan, row, expected) in [
            ("静かな部屋", adjective, "静かな"), ("静かなホテル", adjective, "静かな"),
            ("静かなら", adjective, "静か"), ("静かな部屋", noun, "静か"),
            ("読んでも", verb, "読んでも"), ("読んでも分からない", verb, "読んでも"),
            ("読んでもらう", verb, "読んで")
        ] {
            let tap = JapaneseTap.rank(scan, hint: nil, hits: [row]) { _ in
                XCTFail("These forms must not probe the dictionary again")
                return []
            }
            XCTAssertEqual(cxxStringToSwift(tap[0].matched), expected, scan)
            if cxxStringToSwift(row.matched) != expected {
                XCTAssertFalse(tap[0].trace.isEmpty)
            }
        }
        let limit = JapaneseTap.rank("読んでも", scanLength: 4, hint: nil, hits: [verb]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(limit[0].matched), "読んで")
    }

    func testHonorificStemNeedsVerifiedConjugationAndPoliteContext() throws {
        let prefix = try entry("お", "お")
        let wait = try entry("待ち", "待つ")
        let form = JapaneseTap.rank("お待ちください", hint: nil, hits: [prefix]) { $0 == "待ちください" ? [wait] : [] }
        XCTAssertEqual(cxxStringToSwift(form[0].matched), "お待ち")
        XCTAssertEqual(cxxStringToSwift(form[0].term.expression), "待つ")
        XCTAssertEqual(form[0].trace.map { cxxStringToSwift($0.name) }, ["お〜", "continuative"])
        var wrong = try entry("祭り", "祭り")
        wrong.term.expression = std.string("祀り")
        let noun = JapaneseTap.rank("お祭りの", hint: nil, hits: [prefix]) { _ in [wrong] }
        XCTAssertEqual(cxxStringToSwift(noun[0].matched), "お")
    }

    func testShortVowelsNeedAgreementAndALegitimateStop() throws {
        let word = try entry("すごい", "すごい")
        for (scan, expected) in [
            ("すごいぃ〜", "すごいぃ〜"), ("すごいぉ", "すごい"), ("すごい〜", "すごい"),
            ("すごいー本", "すごいー"), ("すごいーこと", "すごい")
        ] {
            let result = JapaneseTap.rank(scan, hint: nil, hits: [word]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(result[0].matched), expected, scan)
            if expected != "すごい" { XCTAssertFalse(result[0].trace.isEmpty) }
        }
        let volitional = JapaneseTap.rank("帰ろ", scanLength: 2, hint: nil, hits: []) { _ in
            XCTFail("A full scan can still have the missing vowel immediately after it")
            return []
        }
        XCTAssertTrue(volitional.isEmpty)
    }

    func testUncertainBoundaryPreservesGrammarAndStrongSplitCanWin() throws {
        let grammar = try entry("のか", "のか")
        let particle = try entry("の", "の")
        for (value, expected) in [(UInt8(1), "のか"), (UInt8(2), "の")] {
            let model = try XCTUnwrap(JapaneseBoundary(data: Data(repeating: value, count: 65_536)))
            let choice = try XCTUnwrap(model.select(scan: "のか", precedingText: "", top: "のか", hits: [grammar, particle]))
            XCTAssertEqual(cxxStringToSwift(choice.matched), expected)
            if expected == "のか" {
                XCTAssertEqual(choice.trace.map { cxxStringToSwift($0.name) }, ["の＋か"])
            }
        }
        var homophone = grammar
        homophone.term.expression = std.string("野蚊")
        XCTAssertNil(JapaneseTap.grammarForm(top: "のか", scan: "のか", hits: [homophone]))
        XCTAssertNil(JapaneseTap.grammarForm(top: "のか", scan: "のかな", hits: [grammar]))
    }

    func testNamesRequireDictionaryEvidenceAndKeepTheirOriginalSenses() throws {
        var common = try entry("よつば", "よつば")
        common.term.expression = std.string("四葉")
        let short = try entry("順", "順")
        XCTAssertNil(JapaneseNames.honorific("順平くん", [short]))
        XCTAssertNil(JapaneseNames.honorific("よつばちゃん", [common]))
        var name = try entry("よつば", "よつば")
        name.term.reading = std.string("よつば")
        var gloss = GlossaryEntry()
        gloss.dict_name = std.string("JMnedict [test]")
        gloss.glossary = std.string(#""Yotsuba""#)
        for tag in ["", "place", "unclass"] {
            var other = name
            gloss.definition_tags = std.string(tag)
            other.term.glossaries.push_back(gloss)
            XCTAssertNil(JapaneseNames.honorific("よつばちゃん", [other]))
        }
        gloss.definition_tags = std.string("given")
        name.term.glossaries.push_back(gloss)
        XCTAssertNil(JapaneseNames.honorific("よつばさんぽ", [name]))
        XCTAssertNil(JapaneseNames.honorific("よつばちゃんと", [name]))
        XCTAssertNil(JapaneseNames.honorific("よつばちゃん", [try entry("よつばちゃん", "よつばちゃん"), name]))
        let names = JapaneseTap.rank("よつばちゃんが", hint: nil, hits: [common, name]) { _ in [] }
        XCTAssertEqual(names.map(JapaneseTap.matched), ["よつばちゃん", "よつば"])
        XCTAssertEqual(JapaneseTap.expression(names[0]), "よつば")
        XCTAssertEqual(JapaneseTap.trace(names[0]), ["〜ちゃん"])
        let content = DictionaryEntry.entryDict(from: names[0])["glossaries"] as? [[String: Any]]
        XCTAssertEqual(content?.first?["content"] as? String, #""Yotsuba""#)
    }

    func testScanAndNativeCandidateDepthAreIndependentOfDisplayLimit() {
        for delimiter in "。！？!?、，,「」『』…（）()【】．.：:；;“”〝〟〈〉《》 　\n\t" {
            XCTAssertEqual(JapaneseTap.scan("食べるのか\(delimiter)次", limit: 16), "食べるのか")
        }
        XCTAssertEqual(JapaneseTap.scan("𠮷・野！", limit: 3), "𠮷・野")
        XCTAssertEqual(JapaneseTap.scan("𠮷野", limit: 1), "𠮷")
        XCTAssertEqual(JapaneseTap.context("前。猫"), "前。猫")
        XCTAssertEqual(JapaneseTap.context("前😀野家"), "野家")
        XCTAssertEqual(JapaneseTap.searchDepth("はいい人", display: 4), 16)
        XCTAssertEqual(JapaneseTap.searchDepth("しようと思う", display: 4), 64)
        XCTAssertEqual(JapaneseTap.searchDepth("したいよ", display: 16), 64)
    }

    func testWordsRequireOneCompleteTableAndOriginalUTF16Offsets() throws {
        let header = "| Word | Furigana | Romaji | Meaning |\n|---|---|---|---|\n"
        let first = "| 𠮷野 | よしの | Yoshino | surname |"
        let second = "| アーニャ | あーにゃ | Anya | first name |"
        let third = "| アーニャ | あーにゃ | Anya | repeated |"
        let lesson = header + first + "\n" + second + "\n" + third
        func at(_ offset: Int, _ explanation: String) throws -> JapaneseTap.StudyWord? {
            let context = try XCTUnwrap(MangaWordContext(message: [
                "mangaContext": ["id": "p0b3", "text": "𠮷野、アー\nニャアーニャ。", "offset": offset]
            ]))
            return context.alignedWord(explanation: explanation, scan: "アーニャ")
        }
        XCTAssertEqual(try at(4, lesson), .init(surface: "アーニャ", reading: "あーにゃ", meaning: "first name"))
        XCTAssertNil(try at(6, lesson))
        XCTAssertEqual(try at(9, lesson)?.meaning, "repeated")
        XCTAssertNil(try at(4, lesson.replacingOccurrences(of: "Romaji", with: "Notes")))
        XCTAssertNil(try at(4, header + first + "\n\n" + header + second + "\n" + third))
        XCTAssertNil(try at(4, header + first + "\n\n" + second + "\n|---|---|---|---|\n" + third))
        XCTAssertNil(try at(4, lesson.replacingOccurrences(of: "repeated", with: "")))
        XCTAssertNil(try at(4, lesson.replacingOccurrences(of: "repeated", with: "<b>name</b>")))
        XCTAssertNil(try at(4, lesson.replacingOccurrences(of: "repeated", with: "[link](https://example.com)")))
    }

    func testVoicedKanaUseNativeDictionaryBytes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Two generated Yomitan terms, タイプ and ガラス, encoded as precomposed UTF-8.
        let archive = root.appendingPathComponent("kana.zip")
        try XCTUnwrap(Data(base64Encoded: "UEsDBBQAAAAIABeJkV3exTV0LAAAAC8AAAAKAAAAaW5kZXguanNvbqtWKsksyUlVslJQ8k7MS1TSUVBKyy/KTSwBihgDOUWpZZnFmfl5IAWGSrUAUEsDBBQAAAAIABeJkV3g7JbTUQAAAHMAAAAQAAAAdGVybV9iYW5rXzEuanNvbouOVnrctP9x05LHzdOVdBSUHjfOf9zY8rhxO4iTByKA2FBHIVqppLIgVSkWzFEC0SCNax43r3zctBOisedxU+fjxpkYGtNzEouLQTqMwDpjAVBLAQIUAxQAAAAIABeJkV3exTV0LAAAAC8AAAAKAAAAAAAAAAAAAACAAQAAAABpbmRleC5qc29uUEsBAhQDFAAAAAgAF4mRXeDsltNRAAAAcwAAABAAAAAAAAAAAAAAAIABVAAAAHRlcm1fYmFua18xLmpzb25QSwUGAAAAAAIAAgB2AAAA0wAAAAAA")).write(to: archive)
        let title = try DictionaryDownloads.importArchive(at: archive, to: root)
        var query = DictionaryQuery()
        query.add_term_dict(std.string(root.appendingPathComponent(title).path(percentEncoded: false)))
        for (input, term) in [("ﾀｲﾌﾟ", "タイプ"), ("ｶﾞﾗｽ", "ガラス"), ("カ\u{3099}ラス", "ガラス")] {
            let key = JapaneseTap.dictionaryQuery(input)
            XCTAssertEqual(Array(key.utf8), Array(term.utf8))
            XCTAssertFalse(Array(query.query(std.string(key))).isEmpty)
        }
    }

    func testLegacyWordMeaningStopsAtMarkdownLineBreak() throws {
        let context = try XCTUnwrap(MangaWordContext(message: [
            "mangaContext": ["id": "p0b1", "text": "食べる飲む", "offset": 3]
        ]))
        let line = "**Words:** 食べる【たべる; taberu】: to eat; 飲む: to **drink**"
        for separator in ["\n", "\r\n", "  \n", "\r"] {
            let explanation = line + separator + "Next line; grammar here."
            XCTAssertEqual(context.alignedWord(explanation: explanation, scan: "飲む")?.meaning, "to drink")
        }
        for bad in ["[link](https://example.org)", "<b>drink</b>"] {
            XCTAssertNil(context.alignedWord(explanation: line.replacingOccurrences(of: "**drink**", with: bad), scan: "飲む"))
        }
    }

    func testFoldedMangaWordsPreserveRawOffsets() throws {
        let lesson = "Words: タイプ【たいぷ】: type; ガラス【がらす】: glass"
        func word(at offset: Int, scan: String) throws -> String? {
            let context = try XCTUnwrap(MangaWordContext(message: [
                "mangaContext": ["id": "p0b1", "text": "ﾀｲﾌﾟ\r\nカ\u{3099}ラス", "offset": offset]
            ]))
            return context.alignedWord(explanation: lesson, scan: scan)?.surface
        }
        XCTAssertEqual(try word(at: 0, scan: "ﾀｲﾌﾟ"), "タイプ")
        XCTAssertNil(try word(at: 3, scan: "ﾟ"))
        XCTAssertEqual(try word(at: 6, scan: "カ\u{3099}ラス"), "ガラス")
        XCTAssertNil(try word(at: 6, scan: "カラス"))
    }

    func testInlineLegacyStudyWordsAndFallbackAreConservative() throws {
        let context = try XCTUnwrap(MangaWordContext(message: [
            "mangaContext": ["id": "p0b1", "text": "本を", "offset": 0]
        ]))
        let explanation = "Words: 本【ほん; hon】: book; を (o): object\nGrammar: a separate note."
        let word = try XCTUnwrap(context.alignedWord(explanation: explanation, scan: "本を"))
        XCTAssertEqual(word, .init(surface: "本", reading: "ほん", meaning: "book"))
        XCTAssertNil(word.fallback(after: try entry("本", "本")))
        XCTAssertNil(context.alignedWord(explanation: explanation.replacingOccurrences(of: "object", with: "object; unknown"), scan: "本を"))
        let study = JapaneseTap.StudyWord(surface: "アーニャ", reading: "あーにゃ", meaning: #"a "name""#)
        let entry = try XCTUnwrap(study.fallback(after: try entry("アー", "アー")))
        let content = DictionaryEntry.entryDict(from: entry)["glossaries"] as? [[String: Any]]
        XCTAssertEqual(content?.first?["dictionary"] as? String, "Study")
        let stored = try XCTUnwrap(content?.first?["content"] as? String)
        XCTAssertEqual(try JSONDecoder().decode(String.self, from: Data(stored.utf8)), study.meaning)
        XCTAssertNil(JapaneseTap.StudyWord(surface: "本", reading: "hon", meaning: "book").fallback(after: nil))
        XCTAssertNil(JapaneseTap.StudyWord(surface: "本", reading: "ほん", meaning: "gloss unavailable").fallback(after: nil))
    }

    func testExplanatoryEndingUsesTheCorrectLiteralEntry() throws {
        let word = try entry("んだ", "んだ")
        let result = JapaneseTap.rank("んだけどね", hint: nil, hits: [word]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(result[0].matched), "んだけど")
        XCTAssertEqual(cxxStringToSwift(result[0].term.expression), "んだ")
        XCTAssertEqual(result[0].trace.map { cxxStringToSwift($0.name) }, ["んだ＋けど"])
        var wrong = word
        wrong.term.expression = std.string("運だ")
        XCTAssertNil(JapaneseTap.grammarEnding(top: "んだ", scan: "んだけどね", hits: [wrong]))
    }

    func testAdverbialAdjectivesAndConcessiveGuards() throws {
        let verb = try entry("見て", "見る")
        var adj = try tagged("だめ", "adj-na")
        adj.term.expression = std.string("駄目")
        for (scan, row, expected) in [
            ("だめにする", adj, "だめに"), ("だめなこと", adj, "だめな"),
            ("だめについて", adj, "だめ"), ("だめに対して", adj, "だめ"),
            ("見てもわからない", verb, "見ても"), ("見てもいない", verb, "見て"),
            ("見てもらう", verb, "見て"), ("見てものを", verb, "見て")
        ] {
            let tap = JapaneseTap.rank(scan, hint: nil, hits: [row]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(tap[0].matched), expected, scan)
            if expected != cxxStringToSwift(row.matched) { XCTAssertFalse(tap[0].trace.isEmpty) }
        }
    }

    func testSpokenSuruOnKanaNounExplainsEveryStep() throws {
        var noun = try tagged("がまん", "n vs")
        noun.term.expression = std.string("我慢")
        let verb = try entry("してん", "する")
        let tap = JapaneseTap.rank("がまんしてんだよ", hint: nil, hits: [noun]) { _ in [verb] }
        XCTAssertEqual(cxxStringToSwift(tap[0].term.expression), "我慢")
        XCTAssertEqual(cxxStringToSwift(tap[0].matched), "がまんしてんだ")
        XCTAssertEqual(tap[0].trace.map { cxxStringToSwift($0.name) }, ["〜んだ", "-いる", "-て", "〜する"])
    }

    func testProductiveSuffixesKeepTheDictionaryBaseAndNativeInflections() throws {
        let past = try entry("読んだ", "読む")
        let stem = try entry("読み", "読む")
        let group = try entry("私", "私")
        let number = try entry("三", "三")
        for (scan, row, expected) in [
            ("読んだんだね", past, "読んだんだ"), ("読んだこと", past, "読んだこと"),
            ("読んだんだろう", past, "読んだ"), ("読みんだ", stem, "読み"),
            ("私たちは", group, "私たち"), ("私たとえ", group, "私"),
            ("三円", number, "三円"), ("三本木", number, "三")
        ] {
            let result = JapaneseTap.rank(scan, hint: nil, hits: [row]) { _ in
                XCTFail("Productive suffixes require no extra dictionary query")
                return []
            }
            XCTAssertEqual(cxxStringToSwift(result[0].matched), expected, scan)
            XCTAssertEqual(cxxStringToSwift(result[0].term.expression), cxxStringToSwift(row.term.expression))
            if expected != cxxStringToSwift(row.matched) { XCTAssertEqual(result[0].trace.count, row.trace.count + 1) }
        }
    }

    func testHonorificsUseOneProbeAndRetainTheNativeHeadword() throws {
        let prefix = try entry("お", "お")
        let stem = try entry("待ち", "待つ")
        let adjective = try tagged("元気", "adj-na")
        for (scan, row, expected, labels) in [
            ("お待ちしました", stem, "お待ちしました", ["お〜しました", "continuative"]),
            ("お待ちしたい", stem, "お待ちしたい", ["お〜したい", "continuative"]),
            ("お待ちしたくない", stem, "お待ち", ["お〜", "continuative"]),
            ("お元気な方", adjective, "お元気な", ["な形容詞＋な", "お＋語"])
        ] {
            var calls = 0
            let result = JapaneseTap.rank(scan, hint: nil, hits: [prefix]) { query in
                calls += 1
                XCTAssertEqual(query, String(scan.dropFirst()))
                return [row]
            }
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(cxxStringToSwift(result[0].matched), expected)
            XCTAssertEqual(result[0].trace.map { cxxStringToSwift($0.name) }, labels)
            XCTAssertEqual(cxxStringToSwift(result[0].term.expression), cxxStringToSwift(row.term.expression))
        }
    }

    func testFinalParticlesAndPoliteFormsNeverConsumeAFollowingWord() throws {
        let plain = try entry("だ", "だ")
        let polite = try entry("です", "です")
        let adjective = try tagged("静か", "adj-na")
        for (scan, row, expected) in [
            ("だね。", plain, "だね"), ("だよね", plain, "だ"), ("ですし", polite, "ですし"),
            ("静かだね", adjective, "静かだ"), ("静かだろう", adjective, "静か"), ("静かだけど", adjective, "静か")
        ] {
            let tap = JapaneseTap.rank(scan, hint: nil, hits: [row]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(tap[0].matched), expected, scan)
        }
        let limit = JapaneseTap.rank("だよ", scanLength: 2, hint: nil, hits: [plain]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(limit[0].matched), "だ")
    }

    func testTimeAndPurposeMarkersRequireANumeralOrStem() throws {
        let hours = try entry("二時", "二時")
        let counterexample = try entry("当時", "当時")
        let stem = try entry("遊び", "遊ぶ")
        for (scan, row, expected) in [
            ("二時間後", hours, "二時間後"), ("当時間", counterexample, "当時"),
            ("遊びに行く", stem, "遊びに"), ("遊びについて", stem, "遊び")
        ] {
            let tap = JapaneseTap.rank(scan, hint: nil, hits: [row]) { _ in [] }
            XCTAssertEqual(cxxStringToSwift(tap[0].matched), expected, scan)
            if expected != cxxStringToSwift(row.matched) { XCTAssertFalse(tap[0].trace.isEmpty) }
        }
    }

    func testSentenceInitialHaiIsNotSplitIntoTheTopicParticle() throws {
        let model = try XCTUnwrap(JapaneseBoundary(data: Data(repeating: 127, count: 65_536)))
        let hits = [try entry("はい", "はい"), try entry("は", "は")]
        for before in ["", "。", "」", "！"] {
            XCTAssertNil(model.select(scan: "はいい人。", precedingText: before, top: "はい", hits: hits))
        }
        let particle = try XCTUnwrap(model.select(scan: "はいい人。", precedingText: "あの人", top: "はい", hits: hits))
        XCTAssertEqual(cxxStringToSwift(particle.matched), "は")
    }

    func testFormalCopulaAtClauseEndIsNotSplitIntoAStandaloneParticle() throws {
        let model = try XCTUnwrap(JapaneseBoundary(data: Data(repeating: 127, count: 65_536)))
        let hits = [try entry("である", "である"), try entry("で", "で")]
        for scan in ["である", "であるぞ", "である。", "であるか"] {
            XCTAssertNil(model.select(scan: scan, precedingText: "それ", top: "である", hits: hits), scan)
        }
        let split = try XCTUnwrap(model.select(scan: "である意味", precedingText: "そこ", top: "である", hits: hits))
        XCTAssertEqual(cxxStringToSwift(split.matched), "で")
    }

    func testMixedKanaHomophoneSplitsOnlyWithAnActualParticle() throws {
        let model = try XCTUnwrap(JapaneseBoundary(data: Data(count: 65_536)))
        var homophone = try entry("羽織れ", "羽織る")
        homophone.matched = std.string("はオレ")
        let particle = try entry("は", "は")
        let winner = model.select(scan: "はオレたち", precedingText: "私", top: "はオレ", hits: [homophone, particle])
        XCTAssertEqual(cxxStringToSwift(try XCTUnwrap(winner).term.expression), "は")
        XCTAssertNil(model.select(scan: "はオレたち", precedingText: "", top: "はオレ", hits: [homophone, particle]))
        var wrong = particle
        wrong.term.expression = std.string("歯")
        XCTAssertNil(model.select(scan: "はオレたち", precedingText: "私", top: "はオレ", hits: [homophone, wrong]))
        XCTAssertNil(model.select(scan: "はオレたち", precedingText: "私", top: "はオレ", hits: [homophone]))
    }

    func testCompleteReduplicationsAndEmphaticAliasesRequireTheMatchingEntry() throws {
        let entire = try entry("わくわく", "わくわく")
        let repeated = JapaneseTap.rank("わくわくする", hint: nil, hits: [entire]) { _ in [] }
        XCTAssertEqual(repeated[0].trace.map { cxxStringToSwift($0.name) }, ["繰り返し"])
        let short = try entry("わく", "わく")
        let separate = JapaneseTap.rank("わくわく", hint: nil, hits: [short]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(separate[0].matched), "わく")
        var alias = try entry("ぼく", "ぼく")
        alias.term.expression = std.string("僕")
        let long = JapaneseTap.rank("ぼくー", hint: nil, hits: [alias]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(long[0].matched), "ぼくー")
        alias.term.expression = std.string("木")
        let unrelated = JapaneseTap.rank("ぼくー", hint: nil, hits: [alias]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(unrelated[0].matched), "ぼく")
    }

    func testQuestionDoesNotOverrideTheSeventhDayOfAMonth() throws {
        var date = try entry("なのか", "なのか")
        date.term.expression = std.string("七日")
        let explanatory = try entry("なの", "なの")
        let question = JapaneseTap.rank("なのか", precedingText: "本当", hint: nil, hits: [date, explanatory]) { _ in [] }
        XCTAssertEqual(cxxStringToSwift(question[0].term.expression), "なの")
        XCTAssertEqual(question[0].trace.map { cxxStringToSwift($0.name) }, ["なの＋か"])
        for previous in ["", "五月", "12", "二十"] {
            let day = JapaneseTap.rank("なのか", precedingText: previous, hint: nil, hits: [date, explanatory]) { _ in [] }
            XCTAssertNotEqual(day[0].trace.map { cxxStringToSwift($0.name) }, ["なの＋か"])
        }
    }

    private func importFixture(_ root: URL, _ title: String) throws -> URL {
        let archive = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: title, withExtension: "zip", subdirectory: "dictionary-ranking"))
        let imported = try DictionaryDownloads.importArchive(at: archive, to: root)
        XCTAssertEqual(imported, title)
        return root.appendingPathComponent(title, isDirectory: true)
    }
}
