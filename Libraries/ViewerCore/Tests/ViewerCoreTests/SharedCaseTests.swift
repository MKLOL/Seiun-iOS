// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import ViewerCore

/// The cases that the shared core and Android run too.
final class SharedCaseTests: XCTestCase {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../../Dependencies/SuiStudyCore/fixtures").standardizedFileURL

    static func cases<Case: Decodable>(_ name: String) throws -> [Case] {
        try JSONDecoder().decode([Case].self, from: Data(contentsOf: fixtures.appendingPathComponent(name)))
    }

    private struct Subtitles: Decodable {
        struct Cue: Decodable {
            let ms: [Int]
            let text: String
            let translation: String?
        }
        struct Problem: Decodable { let file: String }
        let name: String
        let file: String
        let text: String?
        let base64: Data?
        let translation: String?
        let translationBase64: Data?
        let imported: Bool?
        let cues: [Cue]?
        let problem: Problem?
    }

    func testSubtitleFiles() throws {
        let cases: [Subtitles] = try Self.cases("subtitles/cases.json")
        XCTAssertGreaterThan(cases.count, 40)
        for item in cases {
            let source = try XCTUnwrap(item.base64 ?? item.text.map { Data($0.utf8) })
            guard item.problem?.file != "source" else {
                XCTAssertThrowsError(try SubtitleTrack(data: source, filename: "a." + item.file), item.name) { XCTAssertTrue($0 is SubtitleError) }
                continue
            }
            let track = try SubtitleTrack(data: source, filename: "a." + item.file)
            if let expected = item.cues {
                XCTAssertEqual(track.cues.map(\.text), expected.map(\.text), item.name)
                XCTAssertEqual(track.cues.map { [$0.start, $0.end].map { Int(($0 * 1000).rounded()) } }, expected.map(\.ms), item.name)
            }
            guard let translation = item.translationBase64 ?? item.translation.map({ Data($0.utf8) }) else { continue }
            func lines() throws -> [String: String] {
                let lines = try PretranslatedSRT.parse(translation, source: track, exported: item.imported != true)
                return Dictionary(uniqueKeysWithValues: lines.map { ($0.cue.id, $0.translation) })
            }
            if let expected = item.cues {
                let lines = try lines()
                XCTAssertEqual(track.cues.map { lines[$0.id] }, expected.map(\.translation), item.name)
            } else {
                XCTAssertThrowsError(try lines(), item.name) { XCTAssertTrue($0 is PretranslatedSRT.InvalidFile) }
            }
        }
    }

    private struct InlineReadings: Decodable {
        let name: String
        let text: String
        let shown: String
        let readings: [[String]]
    }

    /// The subtitle is laid out on the main thread while the video plays, so each app folds readings itself.
    func testInlineReadings() throws {
        for item in try Self.cases("subtitles/inline-readings.json") as [InlineReadings] {
            let tokens = Furigana.tokens(item.text)
            XCTAssertEqual(tokens.map(\.surface).joined(), item.shown, item.name)
            XCTAssertEqual(tokens.filter { !$0.isAutomaticReading }.compactMap { token in token.reading.map { [token.surface, $0] } },
                           item.readings, item.name)
        }
    }

    private struct Playback: Decodable {
        struct Moment: Decodable {
            let at: Int
            let active: [Int]
            let keepLast: [Int]
            let previous: Int?
        }
        let name: String
        let cues: [[Int]]
        let moments: [Moment]
    }

    func testLinesOnScreenAndThePreviousButton() throws {
        for item in try Self.cases("subtitles/playback.json") as [Playback] {
            let track = try SubtitleTrack(data: Data(PretranslatedSRT.render(cues: item.cues.map {
                SubtitleCue(start: Double($0[0]) / 1000, end: Double($0[1]) / 1000, text: "\($0[0])")
            }).utf8), filename: "a.srt")
            for moment in item.moments {
                let name = "\(item.name) at \(moment.at)", time = Double(moment.at) / 1000
                XCTAssertEqual(track.active(at: time), moment.active.map { track.cues[$0] }, name)
                XCTAssertEqual(track.active(at: time, keepLast: true), moment.keepLast.map { track.cues[$0] }, name)
                XCTAssertEqual(track.previousPlaybackCue(at: time), moment.previous.map { track.cues[$0] }, name)
            }
        }
    }

    private struct SubtitleFiles: Decodable {
        struct Match: Decodable {
            let japanese: String?
            let translation: String?
            let other: String?
        }
        let name: String
        let videos: [String]
        let files: [String]
        let roles: [String?]?
        let matches: [Match]
    }

    func testSubtitleFilesBesideVideos() throws {
        for item in try Self.cases("videos/subtitle-files.json") as [SubtitleFiles] {
            func url(_ name: String) -> URL { URL(fileURLWithPath: name.hasPrefix("/") ? name : "/v/" + name) }
            let files = item.files.map(url)
            let assigned = SubtitleSelection.assignments(movieStems: item.videos, files: files)
            for (video, match) in zip(item.videos, item.matches) {
                XCTAssertEqual(assigned[video], match.japanese.map(url), "\(item.name): \(video)")
                XCTAssertEqual(SubtitleSelection.translationSidecar(for: video, files: files), match.translation.map(url), "\(item.name): \(video)")
                XCTAssertEqual(SubtitleSelection.otherLanguage(movieStems: [video], files: files.filter { !assigned.values.contains($0) }) != nil, match.other != nil, "\(item.name): \(video)")
            }
            for (file, role) in zip(files, item.roles ?? []) {
                XCTAssertEqual(SubtitleSelection.isTranslationSidecar(file), role == "translation", file.path)
            }
        }
    }
}
