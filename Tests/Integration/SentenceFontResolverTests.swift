import CoreText
import UIKit
import XCTest
@testable import Sui_Manga

nonisolated final class SentenceFontResolverTests: XCTestCase {
    @MainActor func testLateReaderFontDownloadCannotOverrideANewerSelection() async {
        let selection = FontSelection()
        var active = "Original"
        let old = await selection.select("Earlier", download: { _ in
            // Another settings screen completes its choice before the first download.
            let newer = await selection.select("Newer", download: { _ in true }) { active = $0 }
            XCTAssertEqual(newer, .applied)
            return true
        }) { active = $0 }
        XCTAssertEqual(old, .superseded)
        XCTAssertEqual(active, "Newer")
        let stale = await selection.select("Stale", download: { _ in
            selection.invalidate()
            active = "Built-in"
            return false
        }) { active = $0 }
        XCTAssertEqual(stale, .superseded)
        let failed = await selection.select("Unavailable", download: { _ in false }) { active = $0 }
        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(active, "Built-in")
    }

    @MainActor func testCancelledFontChoiceIgnoresAnAlreadyCompletingDownload() async {
        let request = Task { @MainActor in
            let selection = FontSelection()
            let result = await selection.select("Cancelled", download: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }) { _ in XCTFail("Leaving the screen must preserve the selected font") }
            XCTAssertEqual(result, .superseded)
        }
        await request.value
    }

    @MainActor func testMissingFontImportPropagatesFailure() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ttf")
        XCTAssertThrowsError(try FontManager.shared.importFont(from: missing))
    }

    @MainActor func testBuiltInReaderFamiliesKeepTheirJapaneseFacesAndSentenceSize() {
        for (family, expected) in [("Hiragino Mincho ProN", "HiraMinProN-W3"), ("Hiragino Kaku Gothic ProN", "HiraKakuProN-W3")] {
            let font = SentenceFontResolver.sentenceFont(named: family, size: 26)
            XCTAssertEqual(font.fontName, expected)
            XCTAssertEqual(font.pointSize, 28.6, accuracy: 0.0001)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "日本語の漢字とひらがなカタカナ。", attributes: [.font: font]))
            let runs = CTLineGetGlyphRuns(line) as! [CTRun]
            XCTAssertFalse(runs.isEmpty)
            for run in runs {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                let actual = attributes[kCTFontAttributeName] as! CTFont
                XCTAssertEqual(CTFontCopyPostScriptName(actual) as String, expected,
                               "ordinary Japanese must use the selected face rather than a locale fallback")
            }
        }
    }

    @MainActor func testCorrectedImportWithSameFilenameRefreshesTheCachedFaces() throws {
        let original = try XCTUnwrap(UIFont(name: "AvenirNext-Regular", size: 26))
        let installed = try XCTUnwrap(CTFontCopyAttribute(original as CTFont, kCTFontURLAttribute) as? URL)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(installed.pathExtension)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertNil(SentenceFontResolver.font(at: file, preferredPostScriptName: original.fontName, size: 26))
        try FileManager.default.copyItem(at: installed, to: file)
        SentenceFontResolver.invalidateImportedFont(at: file)
        let fixed = SentenceFontResolver.font(at: file, preferredPostScriptName: original.fontName, size: 26)
        XCTAssertEqual(fixed?.fontName, original.fontName)
    }

    @MainActor func testAFontCollectionSelectsTheRequestedFaceInsteadOfItsFirstFace() throws {
        // Use an installed iOS collection; no downloaded fixture or bundled third-party font.
        let installed = try XCTUnwrap(UIFont(name: "AvenirNext-Regular", size: 26))
        let url = try XCTUnwrap(CTFontCopyAttribute(installed as CTFont, kCTFontURLAttribute) as? URL)
        let descriptors = try XCTUnwrap(CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor])
        let names = descriptors.compactMap { CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String }
        XCTAssertGreaterThan(names.count, 1)
        for name in names {
            let resolved = try XCTUnwrap(SentenceFontResolver.font(at: url, preferredPostScriptName: name, size: 26))
            XCTAssertEqual(resolved.fontName, name)
            XCTAssertEqual(resolved.pointSize, 26)
        }
    }

    func testDownloadedFamiliesKeepTheRegularFaceAndHorizontalKyokashoVariant() {
        XCTAssertEqual(FontManager.postScriptName(for: "Klee"), "Klee-Medium")
        XCTAssertEqual(FontManager.postScriptName(for: "Tsukushi A Round Gothic"), "TsukuARdGothic-Regular")
        XCTAssertEqual(FontManager.postScriptName(for: "YuKyokasho", verticalWriting: true), "YuKyo-Medium")
        XCTAssertEqual(FontManager.postScriptName(for: "YuKyokasho", verticalWriting: false), "YuKyo_Yoko-Medium")
        XCTAssertEqual(FontManager.postScriptName(for: "YuMincho"), "YuMin-Medium")
        XCTAssertEqual(FontManager.postScriptName(for: "YuGothic"), "YuGo-Medium")
    }
}
