import AVFoundation
import Network
import SwiftUI
import UIKit
import ViewerCore
import WebKit
import XCTest
import ZipArchive
@testable import Sui_Manga

/// A word added from the popup takes its pronunciation along. Stands in for the audio source and for Anki
/// on a computer; nothing here plays a sound or reaches a real Anki.
nonisolated final class AnkiAudioTests: XCTestCase {
    @MainActor func testMacStudyBatchExportsTwoTimedCardsWithoutOpeningPlayer() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Initialize the manager before installing the temporary lookup query.
        let dictionaries = DictionaryManager.shared
        defer {
            dictionaries.rebuildLookupQuery()
            try? FileManager.default.removeItem(at: root)
        }
        let terms = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Terms", withExtension: "zip",
                                                          subdirectory: "dictionary-ranking"))
        let name = try DictionaryDownloads.importArchive(at: terms, to: root)
        LookupEngine.shared.buildQuery(termPaths: [root.appendingPathComponent(name)], freqPaths: [], pitchPaths: [])
        let sample = try await VideoPlaybackTests.exportMovie(in: root)
        let library = VideoLibraryStore(directory: root.appendingPathComponent("Library"))
        let imported = await library.importURLs([sample])
        let movie = try XCTUnwrap(imported)
        let track = try JSONDecoder().decode(VideoSentenceTrack.self, from: Data(#"{"index":0,"count":1,"codec":0}"#.utf8))
        let config = UserConfig()
        let previous = config.maxResults
        let sources = config.audioSources
        defer {
            config.maxResults = previous
            config.audioSources = sources
        }
        config.audioSources = [AudioSource(url: "\(server.base)/source?word={term}&reading={reading}")]
        config.maxResults = 1 // A popup limit cannot suppress an exact ruby reading.
        var selected: Set<UUID> = []
        for (i, reading) in ["はし", "きょう", "はし"].enumerated() {
            let start = 2.0 + Double(i) * 3
            let cue = SubtitleCue(start: start, end: start + 1.5, text: "橋と橋(\(reading))を渡る")
            let line = StudySubtitle(movieID: movie.id, title: "Film", fingerprint: "ja", cue: cue,
                markdown: "**Bridge**", delay: 0.25, duration: nil, audioTrack: track,
                geometry: StudyFrameGeometry(VideoDisplayGeometry(pixels: .zero)), crop: .full)
            let found = await StudyWordLookup.choice(in: line.text, at: 2, config: config, tokens: line.tokens)
            let word = try XCTUnwrap(found?.word)
            XCTAssertEqual(word.reading, reading)
            library.studyMarks.enqueue(word, for: line)
            if i < 2 { selected = library.studyMarks.readyIDs }
        }
        let unchecked = library.studyMarks.readyIDs.subtracting(selected)
        XCTAssertEqual(unchecked.count, 1)
        XCTAssertTrue(server.requests("addNote").isEmpty)
        let mappings = ["Expression": "{expression}", "Reading": "{reading}", "Meaning": "{glossary}",
                        "Text": "{sentence}", "Translation": "{sentence-translation}", "Picture": "{video-screenshot}",
                        "Audio": "{sasayaki-audio}", "Word": "{audio}", "Source": "{document-title}"]
        try await withAnki(mappings, server: server) {
            AnkiManager.shared.allowDupes = true
            let playback = VideoPlaybackController()
            let reviewed = StudyWordLookup.Settings(config)
            dictionaries.rebuildLookupQuery()
            // The same words still resolve, but the old review cannot authorize this dictionary revision.
            LookupEngine.shared.buildQuery(termPaths: [root.appendingPathComponent(name)], freqPaths: [], pitchPaths: [])
            await StudyAnkiExport.run(library: library, playback: playback, config: config,
                                      selected: selected, lookup: reviewed)
            XCTAssertNil(library.studyMarks.summary, "A stale confirmation must stop before preparation")
            XCTAssertEqual(library.studyMarks.readyIDs, selected.union(unchecked))
            XCTAssertTrue(server.requests("storeMediaFile").isEmpty)
            XCTAssertTrue(server.requests("addNote").isEmpty)

            await StudyAnkiExport.run(library: library, playback: playback, config: config,
                                      selected: selected, lookup: StudyWordLookup.Settings(config))
            XCTAssertNil(playback.movie)
            XCTAssertEqual(Set(library.studyMarks.items.map(\.id)), unchecked, "\(library.studyMarks.problems)")
            let notes = server.requests("addNote")
            let media = server.requests("storeMediaFile")
            XCTAssertEqual(notes.count, 2)
            XCTAssertEqual(media.count, 6)
            let requests = server.paths.filter { $0.hasPrefix("/source") }
            XCTAssertEqual(requests.count, 2, "Each reading must resolve its own pronunciation")
            XCTAssertEqual(Set(requests).count, 2)
            for (i, request) in notes.enumerated() {
                let note = try XCTUnwrap(request["note"] as? [String: Any])
                let fields = try XCTUnwrap(note["fields"] as? [String: String])
                XCTAssertEqual(fields["Expression"], "橋")
                XCTAssertEqual(fields["Reading"], i == 0 ? "はし" : "きょう")
                XCTAssertEqual(fields["Text"], "橋と<b>橋</b>を渡る")
                XCTAssertTrue(try XCTUnwrap(fields["Translation"]).contains("Bridge"))
                XCTAssertTrue(try XCTUnwrap(fields["Meaning"]).contains("bridge"))
                XCTAssertTrue(try XCTUnwrap(fields["Source"]).contains(i == 0 ? "0:02" : "0:05"))
                for (key, suffix) in [("Audio", ".m4a"), ("Picture", ".jpg"), ("Word", ".wav")] {
                    let field = try XCTUnwrap(fields[key])
                    let upload = try XCTUnwrap(media.first {
                        guard let name = $0["filename"] as? String else { return false }
                        return name.hasSuffix(suffix) && field.contains(name)
                    })
                    let encoded = try XCTUnwrap(upload["data"] as? String)
                    let bytes = try XCTUnwrap(Data(base64Encoded: encoded))
                    if key == "Audio" { XCTAssertGreaterThan(try AVAudioPlayer(data: bytes).duration, 2) }
                    else if key == "Word" { XCTAssertEqual(bytes, Self.recording) }
                    else { XCTAssertNotNil(UIImage(data: bytes)) }
                }
            }
        }
    }

    @MainActor func testStudyBatchRechecksPermissionBetweenPronunciationSources() async throws {
        let first = try await StandIn.start(.noRecording)
        defer { first.stop() }
        let next = try await StandIn.start()
        defer { next.stop() }
        let sources = ["\(first.base)/source?word={term}", "\(next.base)/source?word={term}"]
        let word = StudyWordMatch(expression: "猫", reading: "ねこ", matched: "猫", offset: 0)
        var permitted = true
        first.beforeNextReply = { permitted = false }
        do {
            _ = try await StudyWordLookup.pronunciationURL(for: word, sources: sources, while: { permitted })
            XCTFail("A stopped batch cannot advance to the next provider")
        } catch is CancellationError {}
        XCTAssertEqual(first.paths.count, 1)
        XCTAssertTrue(next.paths.isEmpty)
    }

    @MainActor func testStudyBatchNeverOpensMobileDraftOrChangesSettings() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        let mapping = ["Expression": "{expression}", "Sound": "{sasayaki-audio}",
                       "Word": "{audio}", "Picture": "{video-screenshot}"]
        try await withAnki(mapping, server: server) {
            let manager = AnkiManager.shared
            XCTAssertNil(StudyAnkiExport.setupMessage(manager))
            manager.useAnkiConnect = false
            manager.selectedDeck = "Japanese"
            manager.selectedNoteType = "Lapis"
            manager.fieldMappings = mapping
            manager.availableNoteTypes = [AnkiNoteType(name: "Lapis", fields: ["Expression", "Sound", "Word", "Picture"])]
            XCTAssertTrue(manager.canAddNotes)
            let settings = manager.popupSettings
            XCTAssertTrue(StudyAnkiExport.setupMessage(manager)?.contains("AnkiMobile") == true)
            let video = VideoAnkiFields(sentence: "猫", tokens: [], translation: nil, picture: Data([1, 2]))
            let context = MiningContext(sentence: "猫", documentTitle: nil, coverURL: nil,
                sasayakiAudioData: Data([3, 4]), video: video, requiresStudyMedia: true)
            let result = await manager.addNote(content: ["expression": "猫"], context: context,
                openAnkiMobile: { _ in XCTFail("Must not open a draft"); return true })
            XCTAssertFalse(result.added)
            XCTAssertFalse(result.studySubmissionUncertain)
            XCTAssertEqual(settings, manager.popupSettings)
            XCTAssertTrue(server.paths.isEmpty)
        }
    }

    #if !SEIUN_MAC_BUILD
    @MainActor func testStudyBatchRequiresMappedPronunciationWithoutChangingCustomFields() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        let mapping = ["Expression": "{expression}", "Sound": "{sasayaki-audio}", "Picture": "{video-screenshot}"]
        try await withAnki(mapping, server: server) {
            let manager = AnkiManager.shared
            let settings = manager.popupSettings
            XCTAssertTrue(StudyAnkiExport.setupMessage(manager)?.contains("{audio}") == true)
            XCTAssertEqual(settings, manager.popupSettings)
            XCTAssertEqual(manager.fieldMappings, mapping)
            XCTAssertTrue(server.paths.isEmpty)
        }
    }
    #endif

    @MainActor func testStudyBatchRejectsRenamedWordPronunciationBeforeCreatingNote() async throws {
        let server = try await StandIn.start(.renameWordAudio)
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}", "Sound": "{sasayaki-audio}",
                            "Word": "{audio}", "Picture": "{video-screenshot}"], server: server) {
            let video = VideoAnkiFields(sentence: "猫", tokens: [], translation: nil, picture: Data([1, 2]))
            let context = MiningContext(sentence: "猫", documentTitle: nil, coverURL: nil,
                sasayakiAudioData: Data([3, 4]), video: video, requiresStudyMedia: true)
            let failed = await AnkiManager.shared.addNote(
                content: ["expression": "猫", "audio": "\(server.base)/word?id=1"], context: context)
            XCTAssertFalse(failed.added)
            XCTAssertTrue(failed.studyMediaFailed)
            XCTAssertFalse(failed.studySubmissionUncertain)
            XCTAssertTrue(server.requests("addNote").isEmpty)
        }
    }

    @MainActor func testMacStudyMediaDisconnectReportsDefiniteFailureBeforeAddNote() async throws {
        let server = try await StandIn.start(.ankiHangsUp)
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}", "Sound": "{sasayaki-audio}",
                            "Picture": "{video-screenshot}"], server: server) {
            let video = VideoAnkiFields(sentence: "猫", tokens: [], translation: nil, picture: Data([1, 2]))
            let context = MiningContext(sentence: "猫", documentTitle: nil, coverURL: nil,
                sasayakiAudioData: Data([3, 4]), video: video, requiresStudyMedia: true)
            let manager = AnkiManager.shared
            let destination = manager.popupSettings
            let failed = await manager.addNote(content: ["expression": "猫"], context: context,
                isSourceCurrent: { manager.popupSettings == destination })
            XCTAssertFalse(manager.isAnkiConnectReachable)
            XCTAssertTrue(failed.pictureFailed)
            XCTAssertTrue(failed.studyMediaFailed)
            XCTAssertFalse(failed.studySubmissionUncertain)
            XCTAssertTrue(server.requests("addNote").isEmpty)
        }
    }

    @MainActor func testMacStudyUploadFailureAndLostNoteReplyHaveDifferentRetryRules() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}", "Sound": "{sasayaki-audio}",
                            "Picture": "{video-screenshot}"], server: server) {
            let video = VideoAnkiFields(sentence: "猫", tokens: [], translation: nil, picture: Data([1, 2]))
            let context = MiningContext(sentence: "猫", documentTitle: nil, coverURL: nil,
                sasayakiAudioData: Data([3, 4]), video: video, requiresStudyMedia: true)
            let manager = AnkiManager.shared
            let aborted = await manager.addNote(content: ["expression": "猫"], context: context,
                isSourceCurrent: { server.requests("storeMediaFile").isEmpty })
            XCTAssertFalse(aborted.added)
            XCTAssertFalse(aborted.studySubmissionUncertain)
            XCTAssertTrue(server.requests("addNote").isEmpty)
            server.loseNextAddReply = true
            let lost = await manager.addNote(content: ["expression": "猫"], context: context)
            XCTAssertFalse(lost.added)
            XCTAssertTrue(lost.studySubmissionUncertain)
            XCTAssertEqual(server.requests("addNote").count, 1)
        }
    }

    @MainActor func testAnkiBackupStreamsMultipleBlocksAndRejectsOverlappingAndTruncatedImports() async throws {
        let saved = Settings()
        defer { saved.restore() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = root.appendingPathComponent("contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func archive(_ collection: Data) throws -> URL {
            let url = root.appendingPathComponent("\(UUID().uuidString).colpkg")
            try collection.write(to: contents.appendingPathComponent("collection.anki21b"))
            XCTAssertTrue(SSZipArchive.createZipFile(atPath: url.path, withContentsOfDirectory: contents.path))
            return url
        }
        // Synthetic SQLite notes.flds rows 猫, 犬 and a second 猫, plus a zero
        // blob. The database expands to exactly three 128 KiB output chunks.
        let frame = try XCTUnwrap(Data(base64Encoded:
            "KLUv/aAAAAYA5AUA8sklK4An6isbISqZQpNxSbpoYtC5Ni0tWbIbk2NdjKbEhaDWDsFQvi82WBMicqe0F55C25Z1yITJ59CwLbvIRfXUT6Ftb42ALypEjahfVON/0sQEGDmTlcRsNil2OaeBCiKIm7ZkGEbQExnGBx4MGE3Jac1KoSmBUxTlWOeJ+lCfqPs/uQP4vz/OLHDn3O8wbYsBk3hSKjJACAwgoAK6PC7/UY8hGPYxeF+cfZZToA1F/qx/WPAQdYjD8BhEAQDQDQAAAAHf8QDf8QCMmkQBBJi1DAAEAAAABQADEAD4f70IAP6Mf3UvZQAAAAIA7v8gh/P/XQQC"))
        // Concatenated empty zstd frames force a second input chunk as well.
        let padding = try XCTUnwrap(Data(base64Encoded: String(repeating: "KLUv/SAAAQAA", count: 16_384)))
        let valid = try archive(padding + frame)
        let truncated = try archive(frame.dropLast())
        let manager = AnkiManager.shared
        manager.useAnkiConnect = false
        manager.savedWords = ["鳥", "魚"] // known from cards that may be gone by now
        let pending = Task { try await manager.importAnkiBackupAsync(from: valid) }
        for _ in 0..<100 where !manager.isImportingBackup { await Task.yield() }
        XCTAssertTrue(manager.isImportingBackup)
        do {
            try await manager.importAnkiBackupAsync(from: truncated)
            XCTFail("Started two backup imports")
        } catch AnkiManager.ColpkgError.inProgress {}
        manager.useAnkiConnect = true
        manager.savedWords = ["空"]
        manager.addWord("鳥") // a mobile confirmation while the backup is being read
        try await pending.value
        XCTAssertFalse(manager.isImportingBackup)
        XCTAssertEqual(manager.savedWords, ["空"])
        manager.useAnkiConnect = false
        XCTAssertEqual(manager.savedWords, ["猫", "犬", "鳥"])

        do {
            try await manager.importAnkiBackupAsync(from: truncated)
            XCTFail("Accepted a truncated zstd frame")
        } catch AnkiManager.ColpkgError.zstd {}
        XCTAssertFalse(manager.isImportingBackup)
        XCTAssertEqual(manager.savedWords, ["猫", "犬", "鳥"])
        try await manager.importAnkiBackupAsync(from: valid)
        XCTAssertEqual(manager.savedWords, ["猫", "犬"], "a word from before the import is replaced by it")
    }

    func testARecordingAskedForBeforeTheSentenceWasReplayedStaysQuiet() async {
        let player = WordAudioPlayer.shared, card = UUID()
        let asked = await player.silences
        await player.stop(id: UUID())
        let other = await player.silences
        XCTAssertEqual(other, asked, "closing another card silences nothing")
        await player.stop()
        let late = await player.playRecording(Self.recording, extension: "wav", requestedMode: .mix, id: card, silences: asked)
        XCTAssertFalse(late)
        let now = await player.silences
        let wanted = await player.playRecording(Self.recording, extension: "wav", requestedMode: .mix, id: card, silences: now)
        XCTAssertTrue(wanted)
        await player.stop()
    }

    private static let recording: Data = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3_200)!
        samples.frameLength = samples.frameCapacity
        for i in 0..<Int(samples.frameLength) { samples.floatChannelData![0][i] = 0.2 * sin(Float(i) * 0.1) }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: samples)
        } catch { return Data() }
        return (try? Data(contentsOf: url)) ?? Data()
    }()

    @MainActor func testMacSetupOnlyOffersTheStandardLoopbackWithoutReplacingACustomServer() throws {
        XCTAssertEqual(AnkiManager.localAddress, "http://127.0.0.1:8765/")
        for url in [nil, "", " ", "http://127.0.0.1:8765", AnkiManager.localAddress] {
            XCTAssertTrue(AnkiManager.canOfferLocalAddress(url))
        }
        XCTAssertFalse(AnkiManager.canOfferLocalAddress("https://example.test/anki"))
        XCTAssertFalse(AnkiManager.canOfferLocalAddress("http://127.0.0.1:9100"))
    }

    @MainActor func testNewAddressCannotReceiveWordsUntilItsWholeCatalogIsVerified() async throws {
        let original = try await StandIn.start()
        let rejected = try await StandIn.start(.badModelFields)
        let replacement = try await StandIn.start()
        defer { original.stop(); rejected.stop(); replacement.stop() }
        try await withAnki([:], server: original) {
            let anki = AnkiManager.shared
            anki.selectedNoteType = nil
            await anki.fetchAnkiConnect()
            let oldURL = "\(original.base)/anki"
            XCTAssertEqual(anki.configForPersistence?.url, oldURL)
            XCTAssertTrue(anki.canAddNotes)
            anki.fieldMappings["Back"] = "{sentence}"
            var verifiedDuringFetch = false
            rejected.onAction = { action in
                guard action == "modelFieldNames" else { return }
                verifiedDuringFetch = true
                XCTAssertFalse(anki.canAddNotes)
                XCTAssertEqual(anki.ankiConnectConfig?.url, oldURL)
                XCTAssertEqual(anki.configForPersistence?.url, oldURL)
            }
            await anki.fetchAnkiConnect(address: "\(rejected.base)/anki")
            XCTAssertTrue(verifiedDuringFetch)
            XCTAssertFalse(anki.isConnected)
            XCTAssertFalse(anki.canAddNotes)
            XCTAssertEqual(anki.configForPersistence?.url, oldURL)
            XCTAssertEqual(anki.selectedNoteType, "Basic")
            XCTAssertEqual(anki.fieldMappings["Back"], "{sentence}")
            let duplicate = await anki.checkDuplicate(word: "空")
            let blocked = await self.add("空", clip: nil)
            XCTAssertFalse(duplicate)
            XCTAssertFalse(blocked.added)
            for server in [original, rejected] {
                XCTAssertTrue(server.requests("addNote").isEmpty)
                XCTAssertTrue(server.requests("canAddNotesWithErrorDetail").isEmpty)
            }
            let newURL = "\(replacement.base)/anki"
            await anki.fetchAnkiConnect(address: newURL)
            XCTAssertTrue(anki.canAddNotes)
            XCTAssertEqual(anki.configForPersistence?.url, newURL)
            XCTAssertEqual(anki.fieldMappings["Back"], "{sentence}")
            let saved = await self.add("空", clip: nil)
            XCTAssertTrue(saved.added)
            XCTAssertEqual(replacement.requests("addNote").count, 1)
        }
    }

    @MainActor func testConnectionFetchesTheFirstBasicCardAndExportsAUsableNote() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki([:], server: server) {
            let anki = AnkiManager.shared
            anki.selectedNoteType = nil
            anki.selectedDeck = nil
            anki.availableDecks = []
            anki.availableNoteTypes = []
            await anki.fetchAnkiConnect()
            XCTAssertTrue(anki.isConnected)
            XCTAssertNil(anki.connectionMessage)
            XCTAssertEqual(anki.selectedNoteType, "Basic")
            XCTAssertEqual(anki.selectedDeck, "Japanese")
            XCTAssertTrue(anki.canAddNotes)
            let result = await anki.addNote(content: ["expression": "星空", "reading": "ほしぞら", "glossary": "starry sky"],
                context: MiningContext(sentence: "星空がきれい。", documentTitle: nil, coverURL: nil))
            XCTAssertTrue(result.added)
            let note = try XCTUnwrap(server.requests("addNote").first?["note"] as? [String: Any])
            let fields = try XCTUnwrap(note["fields"] as? [String: String])
            XCTAssertEqual(fields["Front"], "星空")
            XCTAssertTrue(fields["Back"]?.hasPrefix("ほしぞら<br>starry sky[sound:seiun_audio_") == true)
            XCTAssertTrue(fields["Back"]?.hasSuffix(".m4a]") == true)
            XCTAssertTrue(anki.needsSasayakiAudio)

            anki.fieldMappings = ["Front": "{reading}", "Back": "{sentence}"]
            await anki.fetchAnkiConnect()
            XCTAssertEqual(anki.fieldMappings["Front"], "{reading}", "A refresh must never replace a custom template")
            anki.fieldMappings.removeValue(forKey: "Front")
            XCTAssertFalse(anki.canAddNotes)
            let blocked = await self.add("犬", clip: nil)
            XCTAssertFalse(blocked.added)
            XCTAssertEqual(server.requests("addNote").count, 1)
        }
    }

    @MainActor func testConnectionRefusesMalformedVersionsAndIncompleteFieldsWithoutReplacingExistingSetup() async throws {
        for failure in [StandIn.Failure.oldVersion, .invalidVersion, .badModelFields, .ankiHangsUp] {
            let server = try await StandIn.start(failure)
            defer { server.stop() }
            try await withAnki(["Expression": "{expression}"], server: server) {
                let anki = AnkiManager.shared
                await anki.fetchAnkiConnect()
                XCTAssertFalse(anki.isConnected)
                XCTAssertNotNil(anki.connectionMessage)
                XCTAssertFalse(anki.isConnecting)
                XCTAssertEqual(anki.selectedNoteType, "Lapis")
                XCTAssertEqual(anki.fieldMappings, ["Expression": "{expression}"])
                XCTAssertEqual(server.requests("deckNames").count, failure == .badModelFields ? 1 : 0)
            }
        }
    }

    @MainActor func testChangingTheDestinationDuringAnUploadCannotSendTheNoteToAnotherCollection() async throws {
        let first = try await StandIn.start()
        let second = try await StandIn.start()
        defer { first.stop(); second.stop() }
        try await withAnki(["Expression": "{expression}", "Sentence": "{sasayaki-audio}"], server: first) {
            first.onAction = { name in
                if name == "storeMediaFile" {
                    AnkiManager.shared.ankiConnectConfig?.url = "\(second.base)/anki"
                }
            }
            let result = await self.add("犬", clip: Data("sentence".utf8))
            XCTAssertFalse(result.added)
            XCTAssertEqual(first.requests("storeMediaFile").count, 1)
            XCTAssertTrue(first.requests("addNote").isEmpty)
            XCTAssertTrue(second.paths.isEmpty)
        }
    }

    @MainActor func testAnkiConnectStopsWhenTheVideoSelectionChangesDuringMediaUpload() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}", "Picture": "{video-screenshot}",
                            "SentenceAudio": "{sasayaki-audio}"], server: server) {
            let video = VideoAnkiFields(sentence: "猫です", tokens: [], translation: nil, picture: Data("frame".utf8))
            let context = MiningContext(sentence: video.sentence, documentTitle: nil, coverURL: nil,
                                        sasayakiAudioData: Self.recording, video: video)
            // The server records each request before replying. Invalidate the
            // source first during the picture upload, then during the final sound.
            for limit in [1, 2] {
                let initial = server.requests("storeMediaFile").count
                let card = await AnkiManager.shared.addNote(content: ["expression": "猫"], context: context,
                    isSourceCurrent: { server.requests("storeMediaFile").count < initial + limit })
                XCTAssertFalse(card.added)
                XCTAssertEqual(server.requests("storeMediaFile").count, initial + limit)
                XCTAssertTrue(server.requests("addNote").isEmpty)
            }
        }
    }

    @MainActor func testOneBatchSeparatesDuplicatesFromValidAndInvalidWords() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}"], server: server) {
            let hits = await AnkiManager.shared.duplicateWords(["空", "雨", "風"])
            XCTAssertEqual(hits, ["雨"])
            XCTAssertEqual(server.requests("canAddNotesWithErrorDetail").count, 1)
            XCTAssertEqual(AnkiManager.shared.savedWords, ["雨"])
        }
    }

    @MainActor func testCustomFirstFieldDoesNotDisableADifferentCardOrAllowRealDuplicates() async throws {
        let server = try await StandIn.start(.duplicate)
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}"], server: server) {
            let anki = AnkiManager.shared
            let context = MiningContext(sentence: "猫が鳴く", documentTitle: nil, coverURL: nil)
            let content = ["expression": "猫", "reading": "ねこ"]
            let original = await anki.addNote(content: content, context: context)
            XCTAssertTrue(original.added)
            let duplicate = await anki.checkDuplicate(word: "猫")
            XCTAssertTrue(duplicate, "The normal expression mapping must still mark duplicates")
            for template in ["{reading}", "{sentence}", "{expression} ({reading})"] {
                anki.editField("Expression", value: template)
                let hits = await anki.duplicateWords(["猫", "犬"])
                XCTAssertTrue(hits.isEmpty)
            }
            anki.editField("Expression", value: "{reading}")
            let falsePositive = await anki.checkDuplicate(word: "猫")
            XCTAssertFalse(falsePositive, "猫 and ねこ are different first-field values")
            XCTAssertEqual(server.requests("canAddNotesWithErrorDetail").count, 1)
            let reading = await anki.addNote(content: content, context: context)
            let repeated = await anki.addNote(content: content, context: context)
            XCTAssertTrue(reading.added)
            XCTAssertFalse(repeated.added)
            let note = try XCTUnwrap(server.requests("addNote").last?["note"] as? [String: Any])
            XCTAssertEqual((note["fields"] as? [String: String])?["Expression"], "ねこ")
            XCTAssertEqual((note["options"] as? [String: Any])?["allowDuplicate"] as? Bool, false)
            Self.configureMatchingMobileCollection()
            let local = await anki.checkDuplicate(word: "猫")
            XCTAssertFalse(local, "Saved expressions cannot establish a duplicate reading in AnkiMobile")
            XCTAssertEqual(anki.fieldMappings, ["Expression": "{reading}"])
        }
    }

    @MainActor func testConnectCachesOnlyTheFirstFieldSentBeforeMappingsChanged() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki(["Expression": "{reading}"], server: server) {
            let anki = AnkiManager.shared
            Self.configureMatchingMobileCollection()
            anki.savedWords = []
            anki.useAnkiConnect = true
            anki.isAnkiConnectReachable = true
            let context = MiningContext(sentence: "猫が鳴く", documentTitle: nil, coverURL: nil)
            server.beforeNextReply = { anki.editField("Expression", value: "{expression}") }
            let custom = await anki.addNote(content: ["expression": "猫", "reading": "ねこ"], context: context)
            XCTAssertTrue(custom.added)
            XCTAssertTrue(anki.savedWords.isEmpty)

            server.beforeNextReply = { anki.editField("Expression", value: "{reading}") }
            let plain = await anki.addNote(content: ["expression": "犬", "reading": "いぬ"], context: context)
            XCTAssertTrue(plain.added)
            XCTAssertEqual(anki.savedWords, ["犬"], "Only the expression-first desktop card can enter its cache")
            Self.configureMatchingMobileCollection()
            anki.editField("Expression", value: "{expression}")
            let hits = await anki.duplicateWords(["猫", "犬"])
            XCTAssertTrue(hits.isEmpty, "Matching field names do not mean the collections are shared")
        }
    }

    @MainActor func testDesktopDuplicatesAndAddsStayOutOfMobileWordBackup() async throws {
        let server = try await StandIn.start(.duplicate)
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}"], server: server) {
            let anki = AnkiManager.shared
            Self.configureMatchingMobileCollection()
            anki.savedWords = ["鳥"]
            anki.useAnkiConnect = true
            anki.isAnkiConnectReachable = true
            XCTAssertTrue(anki.savedWords.isEmpty)
            let duplicate = await anki.checkDuplicate(word: "猫")
            XCTAssertTrue(duplicate)
            let added = await anki.addNote(content: ["expression": "犬"],
                context: MiningContext(sentence: "", documentTitle: nil, coverURL: nil))
            XCTAssertTrue(added.added)
            // A delayed mobile success must update the original cache and file.
            anki.confirmAnkiMobileNote(try XCTUnwrap(URL(string: "seiun://ankiSuccess?expression=fish")))
            XCTAssertEqual(anki.savedWords, ["猫", "犬"])
            anki.useAnkiConnect = false
            let local = await anki.duplicateWords(["鳥", "fish", "猫", "犬"])
            XCTAssertEqual(local, ["鳥", "fish"])
            let file = try BookStorage.getAppDirectory().appendingPathComponent("anki_words.json")
            XCTAssertEqual(try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file)), local)
        }
    }

    @MainActor func testLateDesktopAcknowledgementCannotChangeMobileDuplicates() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}"], server: server) {
            let anki = AnkiManager.shared
            Self.configureMatchingMobileCollection()
            anki.savedWords = ["鳥"]
            anki.useAnkiConnect = true
            anki.isAnkiConnectReachable = true
            server.beforeNextReply = { anki.useAnkiConnect = false }
            let added = await anki.addNote(content: ["expression": "猫"],
                context: MiningContext(sentence: "", documentTitle: nil, coverURL: nil))
            XCTAssertTrue(added.added)
            XCTAssertFalse(anki.useAnkiConnect)
            XCTAssertEqual(anki.savedWords, ["鳥"])
            anki.useAnkiConnect = true
            XCTAssertTrue(anki.savedWords.isEmpty)
        }
    }

    @MainActor func testAnkiValidationErrorsAreNotDuplicates() async throws {
        for failure in [StandIn.Failure.duplicate, .invalidFields] {
            let server = try await StandIn.start(failure)
            defer { server.stop() }
            try await withAnki(["Expression": "{expression}"], server: server) {
                let anki = AnkiManager.shared
                let duplicate = await anki.checkDuplicate(word: "雲")
                XCTAssertEqual(duplicate, failure == .duplicate)
                XCTAssertEqual(anki.savedWords.contains("雲"), failure == .duplicate)
            }
        }
    }

    @MainActor func testSuccessfulAudioNoteClearsAnEarlierDuplicateError() async throws {
        let server = try await StandIn.start(.duplicate)
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}", "Audio": ""], server: server) {
            let anki = AnkiManager.shared
            let first = await add("星空", clip: nil)
            XCTAssertTrue(first.added)
            let repeated = await add("星空", clip: nil)
            XCTAssertFalse(repeated.added)
            XCTAssertEqual(anki.connectionMessage, "cannot create note because it is a duplicate")
            XCTAssertTrue(anki.isConnected)
            anki.fieldMappings["Audio"] = "{audio}"
            let next = await add("花火", clip: nil, audio: "\(server.base)/word?id=1")
            XCTAssertTrue(next.added)
            XCTAssertFalse(next.lacksAudio)
            XCTAssertEqual(server.requests("storeMediaFile").count, 1)
            XCTAssertTrue(anki.isConnected)
            XCTAssertNil(anki.connectionMessage)
        }
    }

    @MainActor func testLateDuplicateRejectionCannotReplaceANewerSuccess() async throws {
        let server = try await StandIn.start(.duplicate)
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}"], server: server) {
            let first = await add("星空", clip: nil)
            XCTAssertTrue(first.added)
            server.beforeNextReply = {
                let fresh = await self.add("花火", clip: nil)
                XCTAssertTrue(fresh.added)
            }
            let repeated = await add("星空", clip: nil)
            XCTAssertFalse(repeated.added)
            XCTAssertNil(AnkiManager.shared.connectionMessage)
        }
    }

    @MainActor func testLateNoteAcknowledgementCannotHideANewerError() async throws {
        let server = try await StandIn.start(.duplicate)
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}"], server: server) {
            // The server accepted the first note but the second response reaches us first.
            server.beforeNextReply = {
                let repeated = await self.add("星空", clip: nil)
                XCTAssertFalse(repeated.added)
            }
            let first = await add("星空", clip: nil)
            XCTAssertTrue(first.added)
            XCTAssertEqual(AnkiManager.shared.connectionMessage, "cannot create note because it is a duplicate")
        }
    }

    @MainActor func testAddingAWordStoresItsSoundAndPlaysItFromTheCard() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}", "Audio": "{audio}", "Spaced": " {audio}\n",
                            "Mixed": "<b>{reading}</b> {audio}", "Tagged": "[sound:{audio}] {reading}"], server: server) {
            let page = try await addFromPopup("猫", reading: "ねこ", server: server)
            let stored = try XCTUnwrap(server.requests("storeMediaFile").first)
            XCTAssertEqual(server.requests("storeMediaFile").count, 1)
            XCTAssertEqual(stored["data"] as? String, Self.recording.base64EncodedString())
            let name = try XCTUnwrap(stored["filename"] as? String)
            XCTAssertTrue(name.hasPrefix("seiun_audio_") && name.hasSuffix(".wav"), name)

            let note = try XCTUnwrap(server.requests("addNote").first?["note"] as? [String: Any])
            let fields = try XCTUnwrap(note["fields"] as? [String: String])
            XCTAssertEqual(fields["Expression"], "猫")
            XCTAssertEqual(fields["Audio"], "[sound:\(name)]")
            XCTAssertEqual(fields["Spaced"]?.trimmingCharacters(in: .whitespacesAndNewlines), "[sound:\(name)]")
            XCTAssertEqual(fields["Mixed"], "<b>ねこ</b> [sound:\(name)]")
            XCTAssertEqual(fields["Tagged"], "[sound:\(name)] ねこ", "The template had Anki's tag already")
            XCTAssertEqual(page.audio, "♪", "Nothing went wrong, so the popup reports nothing")
            XCTAssertEqual(page.mine, "✓")
        }
    }

    @MainActor func testTheSentenceFromTheAudiobookGoesAlongOrIsReportedMissing() async throws {
        let clip = Data("a sentence".utf8)
        for failure in [nil, StandIn.Failure.ankiRefusesMedia] {
            let server = try await StandIn.start(failure)
            defer { server.stop() }
            try await withAnki(["Expression": "{expression}", "Sentence": "{sasayaki-audio}", "Tagged": "[sound:{sasayaki-audio}]"],
                               server: server) {
                let card = await add("猫", clip: clip)
                XCTAssertTrue(card.added)
                XCTAssertEqual(card.lacksAudio, failure != nil)
                let stored = try XCTUnwrap(server.requests("storeMediaFile").first)
                XCTAssertEqual(stored["data"] as? String, clip.base64EncodedString())
                XCTAssertTrue((stored["filename"] as? String)?.hasPrefix("seiun_sasayaki_") == true)
                let sound = failure == nil ? "[sound:\(try XCTUnwrap(stored["filename"] as? String))]" : ""
                let note = try XCTUnwrap(server.requests("addNote").first?["note"] as? [String: Any])
                let fields = try XCTUnwrap(note["fields"] as? [String: String])
                XCTAssertEqual(fields["Sentence"], sound)
                XCTAssertEqual(fields["Tagged"], sound)
                // A book without an audiobook has no sentence to miss.
                let plain = await add("犬", clip: nil)
                XCTAssertTrue(plain.added)
                XCTAssertFalse(plain.lacksAudio)
            }
        }
    }

    @MainActor func testAnkiOutOfReachIsAskedOnceAndTheWordCanBeAddedAgain() async throws {
        let server = try await StandIn.start(.ankiHangsUp)
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}", "Audio": "{audio}", "Sentence": "{sasayaki-audio}"], server: server) {
            let card = await add("猫", clip: Data("a sentence".utf8), audio: "\(server.base)/word?id=1")
            XCTAssertFalse(card.added)
            XCTAssertEqual(card.status, .unconfirmed)
            XCTAssertEqual(server.requests("addNote").count, 0, "It would wait for the whole timeout again")
            XCTAssertEqual(Set(server.requests("storeMediaFile").compactMap { $0["filename"] as? String }).count, 1)
            XCTAssertFalse(AnkiManager.shared.savedWords.contains("猫"))
        }
    }

    @MainActor func testARecordingCalledTextIsStillARecording() async throws {
        let server = try await StandIn.start(.recordingCalledText)
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}", "Audio": "{audio}"], server: server) {
            let card = await add("猫", clip: nil, audio: "\(server.base)/word?id=1")
            XCTAssertTrue(card.added)
            XCTAssertFalse(card.lacksAudio)
            XCTAssertEqual(server.requests("storeMediaFile").first?["data"] as? String, Self.recording.base64EncodedString())
        }
    }

    @MainActor private func add(_ word: String, clip: Data?, audio: String = "") async -> MinedCard {
        await AnkiManager.shared.addNote(content: ["expression": word, "audio": audio], context: MiningContext(
            sentence: word, documentTitle: nil, coverURL: nil, sasayakiAudioData: clip))
    }

    @MainActor func testMissingProviderFallsBackToAppleAndKeepsTheOriginalSentence() async throws {
        for failure in [StandIn.Failure.noRecording, .missingFile, .pageInsteadOfSound, .messageInsteadOfSound, .corruptAudio] {
            let server = try await StandIn.start(failure)
            defer { server.stop() }
            try await withAnki(["Expression": "{expression}", "Audio": "{audio}"], server: server) {
                let page = try await addFromPopup("猫", reading: "ねこ", server: server)
                let note = try XCTUnwrap(server.requests("addNote").first?["note"] as? [String: Any])
                let field = try XCTUnwrap((note["fields"] as? [String: String])?["Audio"])
                XCTAssertTrue(field.hasPrefix("[sound:seiun_audio_") && field.hasSuffix(".m4a]"), "\(failure)")
                let stored = try XCTUnwrap(server.requests("storeMediaFile").first?["data"] as? String)
                let bytes = try XCTUnwrap(Data(base64Encoded: stored))
                XCTAssertGreaterThan(try AVAudioPlayer(data: bytes).duration, 0.05)
                XCTAssertEqual(page.audio, "♪")
                XCTAssertEqual(page.mine, "✓")
            }
        }
    }

    @MainActor func testAnkiConnectBasicKeepsBothSoundsOnTheBack() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki([:], server: server) {
            let anki = AnkiManager.shared
            anki.availableNoteTypes = [AnkiNoteType(name: "Basic", fields: ["Front", "Back"])]
            anki.selectedNoteType = "Basic"
            anki.fieldMappings = ["Front": "{expression}", "Back": "{reading}<br>{glossary}"]
            let clip = Data("selected-sentence".utf8)
            let card = await add("猫", clip: clip, audio: "\(server.base)/word?id=1")
            XCTAssertTrue(card.added && !card.lacksAudio)
            let audio = server.requests("storeMediaFile")
            XCTAssertEqual(audio.count, 2)
            XCTAssertEqual(audio.last?["data"] as? String, clip.base64EncodedString())
            let note = try XCTUnwrap(server.requests("addNote").first?["note"] as? [String: Any])
            let back = try XCTUnwrap((note["fields"] as? [String: String])?["Back"])
            XCTAssertEqual(back.components(separatedBy: "[sound:").count, 3)
            XCTAssertTrue(back.contains("][sound:seiun_sasayaki_"))
        }
    }

    @MainActor func testAnkiMobileCanReadBothClipsEvenAfterAnotherDraft() async throws {
        let saved = Settings(); defer { saved.restore() }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        try Self.recording.write(to: source)
        defer { LocalFileServer.shared.clearMedia(); try? FileManager.default.removeItem(at: source) }
        let anki = AnkiManager.shared
        anki.useAnkiConnect = false
        anki.selectedDeck = "Japanese"
        anki.availableNoteTypes = [AnkiManager.audioNote]
        anki.selectedNoteType = AnkiManager.audioNote.name
        anki.fieldMappings = AnkiManager.audioFields
        var urls = [URL]()
        var clips: [String: Data] = [:]
        for (word, end) in [("水色", 0.12), ("黄色", 0.2)] {
            let clip = try XCTUnwrap(SentenceAudioClip(start: 0, end: end))
            let bytes = await clip.record(recording: source)
            clips[word] = try XCTUnwrap(bytes)
            let result = await anki.addNote(content: ["expression": word], context: MiningContext(
                sentence: word, documentTitle: nil, coverURL: nil, sasayakiAudioData: bytes),
                openAnkiMobile: { urls.append($0); return true })
            XCTAssertEqual(result.status, .pending)
            XCTAssertFalse(result.lacksAudio)
        }
        XCTAssertEqual(urls.count, 2)
        var seen = Set<URL>()
        for url in urls {
            let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            func field(_ name: String) throws -> String { try XCTUnwrap(items.first { $0.name == "fld" + name }?.value) }
            for name in ["Word Audio", "Sentence Audio"] {
                let link = try XCTUnwrap(URL(string: field(name)))
                XCTAssertTrue(seen.insert(link).inserted)
                XCTAssertEqual(link.host, "localhost")
                XCTAssertEqual(link.pathExtension, "m4a")
                let (data, response) = try await URLSession.shared.data(from: link)
                XCTAssertEqual(response.mimeType, "audio/mp4")
                XCTAssertEqual(data.dropFirst(4).prefix(4), Data("ftyp".utf8))
                XCTAssertGreaterThan(try AVAudioPlayer(data: data).duration, 0.05)
                let sentence = try XCTUnwrap(clips[field("Word")])
                if name == "Sentence Audio" { XCTAssertEqual(data, sentence) }
                else { XCTAssertNotEqual(data, sentence) }
            }
        }
    }

    @MainActor func testAnkiMobileCoverOnlyWaitsForServerAndKeepsEachDraft() async throws {
        let saved = Settings()
        let server = LocalFileServer.shared
        server.clearMedia()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { saved.restore(); server.clearMedia(); try? FileManager.default.removeItem(at: file) }
        let anki = AnkiManager.shared
        anki.useAnkiConnect = false
        anki.selectedDeck = "Japanese"
        anki.availableNoteTypes = [AnkiNoteType(name: "Cover", fields: ["Front", "Back"])]
        anki.selectedNoteType = "Cover"
        anki.fieldMappings = ["Front": "{expression}", "Back": "{book-cover}"]
        let missing = await anki.addNote(content: ["expression": "色"],
            context: MiningContext(sentence: "", documentTitle: nil, coverURL: file),
            openAnkiMobile: { url in
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertEqual(fields?.first { $0.name == "fldFront" }?.value, "色")
                XCTAssertNil(fields?.first { $0.name == "fldBack" })
                return true
            })
        XCTAssertEqual(missing.status, .pending)

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2))
        var covers: [URL: Data] = [:]
        for color in [UIColor.red, UIColor.blue] {
            let bytes = renderer.pngData { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
            }
            try bytes.write(to: file)
            var draft: URL?
            let result = await anki.addNote(content: ["expression": "色"],
                context: MiningContext(sentence: "", documentTitle: nil, coverURL: file),
                openAnkiMobile: { url in
                    XCTAssertTrue(server.isReady)
                    draft = url
                    return true
                })
            XCTAssertEqual(result.status, .pending)
            let fields = URLComponents(url: try XCTUnwrap(draft), resolvingAgainstBaseURL: false)?.queryItems
            let address = try XCTUnwrap(fields?.first { $0.name == "fldBack" }?.value)
            let link = try XCTUnwrap(URL(string: address))
            XCTAssertEqual(link.host, "localhost")
            XCTAssertEqual(link.pathExtension, "png")
            covers[link] = bytes
        }
        XCTAssertEqual(covers.count, 2)
        for (link, expected) in covers {
            let (bytes, response) = try await URLSession.shared.data(from: link)
            XCTAssertEqual(response.mimeType, "image/png")
            XCTAssertEqual(bytes, expected)
        }
    }

    @MainActor func testAnkiMobileDownloadsThroughAFragmentedGET() async throws {
        let server = LocalFileServer.shared
        let link = try XCTUnwrap(URL(string: server.serveSound(Self.recording, extension: "wav")))
        defer { server.clearMedia() }
        let ready = await server.waitForMediaServer()
        XCTAssertTrue(ready)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: LocalFileServer.port))
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        connection.start(queue: .main)
        let timeout = Task { try await Task.sleep(for: .seconds(5)); connection.cancel() }
        defer { timeout.cancel(); connection.cancel() }
        func send(_ text: String) async throws {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                connection.send(content: Data(text.utf8), completion: .contentProcessed { error in
                    if let error { done.resume(throwing: error) } else { done.resume() }
                })
            }
        }
        try await send("GET \(link.path.prefix(10))")
        try await Task.sleep(for: .milliseconds(80))
        try await send("\(link.path.dropFirst(10)) HTTP/1.1\r\nHost: localhost\r\n\r\n")
        var response = Data()
        while response.count < Self.recording.count + 16_384 {
            let chunk: Data = try await withCheckedThrowingContinuation { done in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, error in
                    if let error { done.resume(throwing: error) } else { done.resume(returning: data ?? Data()) }
                }
            }
            if chunk.isEmpty { break }
            response.append(chunk)
            if let headers = response.range(of: Data("\r\n\r\n".utf8)),
               response.count >= headers.upperBound + Self.recording.count { break }
        }
        XCTAssertTrue(response.starts(with: Data("HTTP/1.1 200 OK".utf8)))
        let end = try XCTUnwrap(response.range(of: Data("\r\n\r\n".utf8)))
        XCTAssertEqual(response[end.upperBound...], Self.recording)
    }

    @MainActor func testACardWithoutItsSoundIsAddedAndSaysSo() async throws {
        for failure in [StandIn.Failure.ankiRefusesMedia] {
            let server = try await StandIn.start(failure)
            defer { server.stop() }
            try await withAnki(["Expression": "{expression}", "Audio": "{audio}"], server: server) {
                let page = try await addFromPopup("猫", reading: "ねこ", server: server)
                let note = try XCTUnwrap(server.requests("addNote").first?["note"] as? [String: Any])
                XCTAssertEqual((note["fields"] as? [String: String])?["Audio"], "", "\(failure)")
                XCTAssertEqual(page.audio, "✕", "\(failure)")
                XCTAssertEqual(page.mine, "✓", "\(failure)")
            }
        }
    }

    @MainActor func testTheSoundIsNotFetchedForACardThatHasNoPlaceForIt() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}"], server: server) {
            let page = try await addFromPopup("猫", reading: "ねこ", server: server)
            XCTAssertEqual(server.paths.filter { $0.hasPrefix("/source") || $0.hasPrefix("/word") }, [])
            XCTAssertEqual(page.audio, "♪")
        }
    }

    @MainActor func testChangingAnkiModelOnlyExportsItsFieldsAndPreservesOtherMappings() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        let mappings = ["Expression": "{expression}", "Audio": "{audio}",
                        "Clip": "{sasayaki-audio}", "Sentence": "{sentence}"]
        try await withAnki(mappings, server: server) {
            let anki = AnkiManager.shared
            anki.availableNoteTypes.append(AnkiNoteType(name: "Basic", fields: ["Expression"]))
            anki.selectedNoteType = "Basic"
            XCTAssertFalse(anki.needsAudio)
            XCTAssertFalse(anki.needsSasayakiAudio)
            XCTAssertFalse(anki.ankiMobileLacksAudio(wordLink: nil, hasSentence: true))

            let link = "\(server.base)/word?id=1"
            let context = MiningContext(sentence: "猫が眠る", documentTitle: nil, coverURL: nil)
            let url = try XCTUnwrap(anki.ankiMobileURL(content: ["expression": "猫", "audio": link],
                                                      context: context, deck: "Japanese", noteType: "Basic"))
            let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertEqual(items.filter { $0.name.hasPrefix("fld") }, [URLQueryItem(name: "fldExpression", value: "猫")])

            let card = await add("猫", clip: Data("clip".utf8), audio: link)
            XCTAssertTrue(card.added)
            XCTAssertFalse(card.lacksAudio)
            XCTAssertFalse(server.paths.contains { $0.hasPrefix("/word") })
            XCTAssertTrue(server.requests("storeMediaFile").isEmpty)
            let note = try XCTUnwrap(server.requests("addNote").first?["note"] as? [String: Any])
            XCTAssertEqual(note["fields"] as? [String: String], ["Expression": "猫"])

            anki.selectedNoteType = "Lapis"
            XCTAssertEqual(anki.fieldMappings, mappings)
            XCTAssertTrue(anki.needsAudio)
            XCTAssertTrue(anki.needsSasayakiAudio)
        }
    }

    @MainActor func testUnusedDictionaryMediaCannotBlockAnkiConnectExport() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}"], server: server) {
            let unused = ["dictionary": "Other glossary", "path": "missing.png", "filename": "unused.png"]
            let media = String(decoding: try JSONSerialization.data(withJSONObject: [unused]), as: UTF8.self)
            let card = await AnkiManager.shared.addNote(content: ["expression": "猫", "dictionaryMedia": media],
                context: MiningContext(sentence: "", documentTitle: nil, coverURL: nil))
            XCTAssertTrue(card.added)
            XCTAssertTrue(server.requests("storeMediaFile").isEmpty)
            XCTAssertEqual(server.requests("addNote").count, 1)
        }
    }

    @MainActor func testDisabledAnkiConnectDoesNotProbeTheSavedAddress() async throws {
        let server = try await StandIn.start(.ankiHangsUp)
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}"], server: server) {
            let anki = AnkiManager.shared
            anki.isAnkiConnectReachable = true
            anki.ankiConnectConfig?.url = "\(server.base)/anki-other"
            XCTAssertFalse(anki.isAnkiConnectReachable)
            anki.isAnkiConnectReachable = true
            anki.useAnkiConnect = false
            XCTAssertFalse(anki.isAnkiConnectReachable)
            await anki.pingAnkiConnect()
            XCTAssertTrue(server.paths.isEmpty)
        }
    }

    @MainActor func testLegacyDesktopCatalogCannotActivateAnkiMobileEvenAfterRestart() async throws {
        let saved = Settings(); defer { saved.restore() }
        let anki = AnkiManager.shared
        let legacy = """
        {"selectedDeck":"Desktop","selectedNoteType":"Basic","allowDupes":true,"tags":"study",
         "useAnkiConnect":true,"fieldMappings":{"Front":"custom","SentenceAudio":"other"},
         "availableDecks":["Desktop"],"availableNoteTypes":[{"name":"Basic","fields":["Front","Back"]},
         {"name":"Lapis","fields":["Expression","SentenceAudio"]}]}
        """
        anki.restore(try JSONDecoder().decode(AnkiManager.SavedSettings.self, from: Data(legacy.utf8)))
        XCTAssertTrue(anki.useAnkiConnect)
        anki.useAnkiConnect = false
        anki.save()
        let file = try BookStorage.getAppDirectory().appendingPathComponent("anki_config.json")
        let data = try Data(contentsOf: file)
        XCTAssertTrue(try JSONDecoder().decode(AnkiConfig.self, from: data).availableDecks.isEmpty)
        anki.useAnkiConnect = true
        anki.restore(try JSONDecoder().decode(AnkiManager.SavedSettings.self, from: data))
        XCTAssertFalse(anki.useAnkiConnect || anki.isConnected || anki.canAddNotes)
        XCTAssertTrue(anki.availableDecks.isEmpty && anki.availableNoteTypes.isEmpty)
        XCTAssertNil(anki.selectedDeck)
        XCTAssertNil(anki.selectedNoteType)
        let result = await anki.addNote(content: ["expression": "猫"],
            context: MiningContext(sentence: "", documentTitle: nil, coverURL: nil),
            openAnkiMobile: { _ in XCTFail("Opened a desktop-only destination in AnkiMobile"); return true })
        XCTAssertEqual(result.status, .unconfirmed)
        anki.useAnkiConnect = true
        XCTAssertFalse(anki.canAddNotes)
        XCTAssertEqual(anki.availableDecks, ["Desktop"])
        XCTAssertEqual(anki.selectedNoteType, "Basic")
        XCTAssertEqual(anki.fieldMappings["Front"], "custom")
        XCTAssertEqual(anki.mappingHistory.inactive["Lapis"], ["SentenceAudio": "other"])
        XCTAssertTrue(anki.allowDupes)
        XCTAssertEqual(anki.tags, "study")
    }

    @MainActor func testMobileAndDesktopTemplatesSurviveRefreshRestartAndOfflineSwitch() async throws {
        let saved = Settings(); defer { saved.restore() }
        let server = try await StandIn.start()
        let offline = try await StandIn.start(.ankiHangsUp)
        defer { server.stop(); offline.stop() }
        let anki = AnkiManager.shared
        let legacy = """
        {"selectedDeck":"Phone","selectedNoteType":"Basic","allowDupes":false,
         "fieldMappings":{"Front":"{reading}","Back":"{single-glossary-old}"},
         "availableDecks":["Phone"],"availableNoteTypes":[{"name":"Basic","fields":["Front","Back"]}]}
        """
        anki.restore(try JSONDecoder().decode(AnkiManager.SavedSettings.self, from: Data(legacy.utf8)))
        XCTAssertTrue(anki.canAddNotes)
        anki.useAnkiConnect = true
        await anki.fetchAnkiConnect(address: "\(server.base)/anki")
        XCTAssertTrue(anki.isConnected)
        anki.selectDeck("Japanese")
        anki.editField("Front", value: "{expression}")
        anki.editField("Back", value: "")
        anki.updateHandlebar(old: "old", new: "new")
        let persisted = try JSONEncoder().encode(anki.savedSettings)
        anki.useAnkiConnect = false
        anki.restore(try JSONDecoder().decode(AnkiManager.SavedSettings.self, from: persisted))
        XCTAssertTrue(anki.useAnkiConnect)
        XCTAssertFalse(anki.canAddNotes)
        await anki.fetchAnkiConnect(address: "\(offline.base)/anki")
        XCTAssertNotNil(anki.connectionMessage)
        anki.useAnkiConnect = false
        XCTAssertTrue(anki.isConnected && anki.canAddNotes)
        XCTAssertEqual(anki.availableDecks, ["Phone"])
        XCTAssertEqual(anki.selectedDeck, "Phone")
        XCTAssertEqual(anki.availableNoteTypes.map(\.name), ["Basic"])
        XCTAssertEqual(anki.fieldMappings, ["Front": "{reading}", "Back": "{single-glossary-new}"])
        anki.useAnkiConnect = true
        XCTAssertEqual(anki.selectedDeck, "Japanese")
        XCTAssertEqual(anki.fieldMappings, ["Front": "{expression}"])
        XCTAssertTrue(anki.canReconnectFromPopup)
        await anki.reconnectFromPopup()
        XCTAssertTrue(anki.canAddNotes)
        XCTAssertEqual(anki.fieldMappings, ["Front": "{expression}"])
    }

    @MainActor func testLateDesktopCatalogCannotReplaceMobileAfterSwitch() async throws {
        let saved = Settings(); defer { saved.restore() }
        let server = try await StandIn.start()
        defer { server.stop() }
        let anki = AnkiManager.shared
        anki.useAnkiConnect = false
        anki.destination = .init(deck: "Phone", model: "Mobile", mappings: ["Word": "{reading}"],
                                 decks: ["Phone"], models: [.init(name: "Mobile", fields: ["Word"])])
        anki.useAnkiConnect = true
        server.onAction = { action in
            if action == "modelFieldNames" { anki.useAnkiConnect = false }
        }
        await anki.fetchAnkiConnect(address: "\(server.base)/anki")
        XCTAssertFalse(anki.useAnkiConnect || anki.isConnecting || anki.isAnkiConnectReachable)
        XCTAssertNil(anki.connectionMessage)
        XCTAssertEqual(anki.availableDecks, ["Phone"])
        XCTAssertEqual(anki.selectedNoteType, "Mobile")
        XCTAssertEqual(anki.fieldMappings, ["Word": "{reading}"])
        XCTAssertTrue(anki.canAddNotes)
    }

    @MainActor func testOnlyAnOpenedAnkiMobileURLWaitsForConfirmation() async {
        let saved = Settings(); defer { saved.restore() }
        let anki = AnkiManager.shared
        anki.useAnkiConnect = false
        anki.selectedDeck = "Japanese"
        anki.selectedNoteType = "Lapis"
        anki.fieldMappings = ["Expression": "{expression}"]
        for opened in [false, true] {
            let card = await anki.addNote(content: ["expression": "猫"],
                                          context: MiningContext(sentence: "", documentTitle: nil, coverURL: nil),
                                          openAnkiMobile: { _ in opened })
            XCTAssertEqual(card.status, opened ? .pending : .unconfirmed)
            XCTAssertFalse(card.added)
        }
    }

    @MainActor func testAnkiMobileSuccessCarriesTheDraftEvenForAnExistingWord() async throws {
        let saved = Settings(); defer { saved.restore() }
        let anki = AnkiManager.shared
        anki.useAnkiConnect = false
        anki.savedWords = ["猫"]
        anki.fieldMappings = ["Expression": "{expression}"]
        let draft = "1234-5678-9012-3456"
        let url = try XCTUnwrap(anki.ankiMobileURL(content: ["expression": "猫", "mobileDraft": draft],
            context: MiningContext(sentence: "", documentTitle: nil, coverURL: nil), deck: "Japanese", noteType: "Lapis"))
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let success = try XCTUnwrap(items.first { $0.name == "x-success" }?.value)
        let callback = try XCTUnwrap(URL(string: success))
        let confirmed = expectation(forNotification: AnkiManager.mobileDraftSaved, object: nil) {
            $0.object as? String == draft
        }
        anki.confirmAnkiMobileNote(callback)
        await fulfillment(of: [confirmed], timeout: 1)
        anki.confirmAnkiMobileNote(try XCTUnwrap(URL(string: "seiun://ankiSuccess?expression=legacy")))
        XCTAssertEqual(anki.savedWords, ["猫", "legacy"])
    }

    @MainActor func testDelayedMobileCallbacksUseTheFirstFieldOfEachDraft() async throws {
        let saved = Settings(); defer { saved.restore() }
        let anki = AnkiManager.shared
        anki.useAnkiConnect = false
        anki.savedWords = []
        anki.availableNoteTypes = [AnkiNoteType(name: "Lapis", fields: ["Expression"])]
        anki.selectedNoteType = "Lapis"
        for (word, mapping, next) in [("猫", "{reading}", "{expression}"), ("犬", "{expression}", "{reading}")] {
            anki.fieldMappings = ["Expression": mapping]
            let draft = UUID().uuidString
            let url = try XCTUnwrap(anki.ankiMobileURL(
                content: ["expression": word, "reading": word == "猫" ? "ねこ" : "いぬ", "mobileDraft": draft],
                context: MiningContext(sentence: "", documentTitle: nil, coverURL: nil), deck: "Japanese", noteType: "Lapis"))
            let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            let success = try XCTUnwrap(items.first { $0.name == "x-success" }?.value)
            let confirmed = expectation(forNotification: AnkiManager.mobileDraftSaved, object: nil) {
                $0.object as? String == draft
            }
            anki.fieldMappings = ["Expression": next]
            anki.confirmAnkiMobileNote(try XCTUnwrap(URL(string: success)))
            await fulfillment(of: [confirmed], timeout: 1)
        }
        anki.fieldMappings = ["Expression": "{expression}"]
        let hits = await anki.duplicateWords(["猫", "犬"])
        XCTAssertEqual(hits, ["犬"])
    }

    func testMediaExtensionsAreShortASCIIComponents() {
        XCTAssertEqual(AnkiManager.mediaExtension("image/a.PNG"), "png")
        for path in ["image", "x.\"bad", "x.日本語", "file.jpg?<", "file.thisiswaytoolong"] {
            XCTAssertEqual(AnkiManager.mediaExtension(path), "")
        }
    }

    @MainActor func testAnkiMobileWarnsWhenASentenceWouldBeDropped() {
        let saved = Settings(); defer { saved.restore() }
        let anki = AnkiManager.shared
        anki.useAnkiConnect = false
        anki.fieldMappings = ["Sentence": "{sentence} [sound:{sasayaki-audio}]"]
        XCTAssertTrue(anki.hasUnsupportedMobileAudioMapping)
        XCTAssertTrue(anki.ankiMobileLacksAudio(wordLink: nil, hasSentence: true))
        XCTAssertFalse(anki.ankiMobileLacksAudio(wordLink: nil, hasSentence: false))
        anki.fieldMappings["Clip"] = " [sound:{sasayaki-audio}] "
        XCTAssertFalse(anki.hasUnsupportedMobileAudioMapping)
        XCTAssertFalse(anki.ankiMobileLacksAudio(wordLink: nil, hasSentence: true))
        anki.fieldMappings["Word"] = "{audio} {reading}"
        XCTAssertTrue(anki.ankiMobileLacksAudio(wordLink: "https://example.test/cat.mp3", hasSentence: true))
        anki.useAnkiConnect = true
        XCTAssertFalse(anki.hasUnsupportedMobileAudioMapping)
    }

    @MainActor func testAnkiMobileGetsALinkItDownloads() throws {
        let saved = Settings(); defer { saved.restore() }
        let anki = AnkiManager.shared
        anki.fieldMappings = ["Audio": "{audio} ", "Mixed": "{reading} {audio}", "Two": "{expression}{audio}",
                              "Tagged": "[sound:{audio}]", "Beside": "{reading}[sound:{audio}]"]
        func fields(_ audio: String) throws -> [String: String] {
            let url = try XCTUnwrap(anki.ankiMobileURL(
                content: ["expression": "猫", "reading": "ねこ", "audio": audio],
                context: MiningContext(sentence: "", documentTitle: nil, coverURL: nil), deck: "Japanese", noteType: "Lapis"))
            let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        }
        // AnkiMobile reads the extension off the end of the link.
        for (link, expected) in [
            "http://localhost:8765/localaudio/nhk16/a.mp3": "http://localhost:8765/localaudio/nhk16/a.mp3",
            "https://audio.example/a.OGG": "https://audio.example/a.OGG",
            "https://audio.example/get": "https://audio.example/get?ext=.mp3",
            "https://audio.example/?term=%E7%8C%AB&reading=x": "https://audio.example/?term=%E7%8C%AB&reading=x&ext=.mp3",
            "https://audio.example/a.m4a?key=1": "https://audio.example/a.m4a?key=1&ext=.m4a",
        ] {
            let sent = try fields(link)
            XCTAssertEqual(sent["fldAudio"], expected)
            XCTAssertEqual(sent["fldMixed"], "ねこ ", "An address next to text would stay on the card as text")
            XCTAssertEqual(sent["fldTwo"], "猫")
            XCTAssertEqual(sent["fldTagged"], expected)
            XCTAssertEqual(sent["fldBeside"], "ねこ")
        }
        XCTAssertNil(try fields("")["fldAudio"])
    }

    // MARK: - The real popup

    @MainActor func testPopupReconnectOnlyUsesConfirmedAddressAndDoesNotReplaceMissingModel() async throws {
        let server = try await StandIn.start()
        let draft = try await StandIn.start()
        defer { server.stop(); draft.stop() }
        try await withAnki(["Expression": "{expression}"], server: server) {
            let anki = AnkiManager.shared
            let verified = anki.ankiConnectConfig
            anki.configForPersistence = verified
            anki.ankiConnectConfig?.url = "\(draft.base)/anki"
            XCTAssertFalse(anki.canReconnectFromPopup)
            await anki.reconnectFromPopup()
            XCTAssertTrue(draft.paths.isEmpty && server.paths.isEmpty)
            anki.ankiConnectConfig = verified
            anki.useAnkiConnect = false
            await anki.reconnectFromPopup()
            XCTAssertTrue(server.paths.isEmpty)
            anki.useAnkiConnect = true
            XCTAssertTrue(anki.canReconnectFromPopup)
            await anki.reconnectFromPopup()
            XCTAssertEqual(server.requests("version").count, 1)
            XCTAssertNil(anki.selectedNoteType, "The new catalogue lacks Lapis")
            XCTAssertFalse(anki.canAddNotes || anki.canReconnectFromPopup)
            XCTAssertEqual(anki.mappingHistory.inactive["Lapis"], ["Expression": "{expression}"])
            XCTAssertTrue(server.requests("addNote").isEmpty && draft.paths.isEmpty)
        }
    }

    @MainActor func testPopupReconnectPreservesCustomFieldsAcrossSmallerLapisProfiles() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        let templates = [
            "Expression": "{expression}", "Meaning": "{glossary}", "Picture": "{book-cover}",
            "SentenceAudio": "[sound:{sasayaki-audio}]", "Notes": "{single-glossary-old}"
        ]
        try await withAnki(templates, server: server) {
            let anki = AnkiManager.shared
            let full = try XCTUnwrap(anki.availableNoteTypes.first)
            let verified = anki.ankiConnectConfig
            anki.configForPersistence = verified
            server.lapisFields = ["Expression", "Meaning"]
            anki.isAnkiConnectReachable = false
            XCTAssertTrue(anki.canReconnectFromPopup)
            await anki.reconnectFromPopup()
            XCTAssertTrue(anki.canAddNotes)
            XCTAssertEqual(anki.fieldMappings, ["Expression": "{expression}", "Meaning": "{glossary}"])
            XCTAssertFalse(anki.needsSasayakiAudio || anki.needsVideoPicture)
            XCTAssertTrue(server.requests("addNote").isEmpty)

            // A relaunch, a renamed dictionary and an explicit edit on the reduced profile.
            let file = try BookStorage.getAppDirectory().appendingPathComponent("anki_config.json")
            let saved = try JSONDecoder().decode(AnkiConfig.self, from: Data(contentsOf: file))
            anki.mappingHistory = try XCTUnwrap(saved.mappingHistory)
            anki.updateHandlebar(old: "old", new: "new")
            anki.editField("Meaning", value: "")
            anki.selectModel("Basic")
            anki.selectModel("Lapis")
            anki.selectDeck("Default")
            XCTAssertEqual(anki.fieldMappings, ["Expression": "{expression}"])
            XCTAssertFalse(anki.needsSasayakiAudio || anki.needsVideoPicture)

            server.lapisFields = full.fields
            anki.isAnkiConnectReachable = false
            await anki.reconnectFromPopup()
            var expected = templates
            expected["Meaning"] = nil
            expected["Notes"] = "{single-glossary-new}"
            XCTAssertEqual(anki.fieldMappings, expected)
            XCTAssertNil(anki.mappingHistory.inactive["Lapis"])
            XCTAssertTrue(anki.needsSasayakiAudio && anki.needsVideoPicture)
            XCTAssertEqual(anki.selectedDeck, "Default")

            anki.editField("Picture", value: "")
            server.lapisFields = ["Expression"]
            await anki.fetchAnkiConnect()
            server.lapisFields = full.fields
            await anki.fetchAnkiConnect()
            expected["Picture"] = nil
            XCTAssertEqual(anki.fieldMappings, expected, "A manually cleared field must stay empty")
        }
    }

    @MainActor func testOpenPopupFollowsDelayedDiscoveryAndReconnectNeverResendsAnUnconfirmedCard() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki(["Front": "{expression}"], server: server) {
            let anki = AnkiManager.shared
            anki.selectedNoteType = "Basic"
            anki.availableNoteTypes = [AnkiNoteType(name: "Basic", fields: ["Front", "Back"])]
            anki.configForPersistence = anki.ankiConnectConfig
            anki.isAnkiConnectReachable = false
            var delay = true
            defer { delay = false }
            server.beforeNextReply = {
                while delay { try? await Task.sleep(for: .milliseconds(10)) }
            }
            let discovery = Task { await anki.pingAnkiConnect() }
            for _ in 0..<100 where !anki.isConnecting { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(anki.isConnecting)

            let popup = PopupWebView(content: #"<div id="entries-container"></div>"#, position: .zero,
                                     clearSelection: false, lookupEntries: [[
                "expression": "猫", "reading": "ねこ", "matched": "猫", "rules": [], "frequencies": [],
                "pitches": [], "glossaries": [["dictionary": "First", "content": "Cat"]]
            ]], onMine: { content in
                await anki.addNote(content: content, context: MiningContext(sentence: "猫", documentTitle: nil, coverURL: nil))
            })
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: popup)
            window.isHidden = false
            defer { window.isHidden = true; window.rootViewController = nil }
            @MainActor func webView(_ view: UIView) -> WKWebView? {
                if let web = view as? WKWebView { return web }
                return view.subviews.lazy.compactMap { webView($0) }.first
            }
            @MainActor func waitForButton(_ title: String) async throws -> WKWebView {
                for _ in 0..<400 {
                    if let web = webView(window),
                       (try? await web.evaluateJavaScript("document.querySelector('.mine-button')?.getAttribute('aria-label')")) as? String == title {
                        return web
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTFail("Missing Anki control: \(title)")
                throw URLError(.timedOut)
            }
            let web = try await waitForButton("Connecting to Anki")
            _ = try await web.evaluateJavaScript("window.initialHeader = document.querySelector('.entry-header'); true")
            delay = false
            await discovery.value
            _ = try await waitForButton("Add to Anki")
            server.loseNextAddReply = true
            _ = try await web.evaluateJavaScript("document.querySelector('.mine-button').click()")
            _ = try await waitForButton("Reconnect to Anki")
            XCTAssertEqual(server.requests("addNote").count, 1)
            XCTAssertEqual(server.requests("version").count, 1)
            _ = try await web.evaluateJavaScript("const retry = document.querySelector('.mine-button'); retry.click(); retry.click()")
            _ = try await waitForButton("In Anki")
            let unchanged = try await web.evaluateJavaScript("window.initialHeader === document.querySelector('.entry-header') && document.querySelector('.mine-button').disabled")
            XCTAssertEqual(unchanged as? Bool, true)
            XCTAssertEqual(server.requests("version").count, 2)
            XCTAssertEqual(server.requests("canAddNotesWithErrorDetail").count, 2)
            XCTAssertEqual(server.requests("addNote").count, 1, "A missing reply can still mean the note was saved")
        }
    }

    /// The page looks for the recording before the app hears of the card, and a video's picture and
    /// sound come from the paused player. Closing the popup before then lost the card.
    @MainActor func testAPopupCannotBeClosedWhileThatWouldLoseItsCard() async throws {
        let cue = SubtitleCue(start: 0, end: 1, text: "猫")
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}", "Audio": "{audio}"], server: server) {
            for (word, inVideo) in [("猫", false), ("犬", true)] {
                var held: Bool?, dismissed = 0, taps = 0
                let popup = PopupWebView(content: """
                <script>
                    window.audioSources = ['https://audio.invalid/{term}'];
                    window.canMine = window.useAnkiConnect = true;
                    const load = window.fetch.bind(window);
                    window.fetch = url => !String(url).startsWith('audio:') ? load(url)
                        : new Promise(done => { window.foundRecording = () => done({json: async () => ({})}); });
                </script>
                <div id="entries-container"></div>
                """, position: .zero, clearSelection: false, lookupEntries: [[
                    "expression": word, "reading": word, "matched": word, "rules": [], "frequencies": [], "pitches": [],
                    "glossaries": [["dictionary": "First", "content": "Cat"]],
                ]], onMine: {
                    held = CardInProgress.shared.holdsLookup
                    return await AnkiManager.shared.addNote(content: $0, context: MiningContext(sentence: "猫", documentTitle: nil, coverURL: nil))
                }, onTapOutside: { taps += 1 }, onSwipeDismiss: { dismissed += 1 })
                let context = inVideo ? VideoMiningContext(cue: cue, playback: VideoPlaybackController(), translation: nil) : nil
                let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let window = UIWindow(windowScene: scene)
                window.rootViewController = UIHostingController(rootView: popup.environment(\.videoMiningContext, context))
                window.isHidden = false
                defer { window.isHidden = true; window.rootViewController = nil }
                @MainActor func findWebView(_ view: UIView) -> WKWebView? {
                    (view as? WKWebView) ?? view.subviews.lazy.compactMap { findWebView($0) }.first
                }
                @MainActor func wait(_ what: String, _ done: @MainActor () async -> Bool) async throws {
                    for _ in 0..<800 {
                        if await done() { return }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    XCTFail("\(what), in video: \(inVideo)")
                    throw URLError(.timedOut)
                }
                @MainActor func page(_ script: String) async -> Bool {
                    guard let web = findWebView(window) else { return false }
                    return (try? await web.evaluateJavaScript(script)) as? Bool == true
                }
                let close = "webkit.messageHandlers.swipeDismiss.postMessage(null); webkit.messageHandlers.tapOutside.postMessage(null); true"
                try await wait("no button") { await page("document.querySelector('.mine-button')?.disabled === false") }
                _ = await page("document.querySelector('.mine-button').click(); true")
                try await wait("not looking for the recording") { await page("Boolean(window.foundRecording)") }
                XCTAssertTrue(CardInProgress.shared.holdsLookup)
                _ = await page(close)
                _ = await page("true")
                XCTAssertEqual([dismissed, taps], [0, 0])
                _ = await page("window.foundRecording(); true")
                try await wait("no card") { held != nil && !CardInProgress.shared.holdsLookup }
                XCTAssertEqual(held, inVideo, "elsewhere the card is safe once the app has it")
                _ = await page(close)
                try await wait("still held") { [dismissed, taps] == [1, 1] }
            }
        }
    }

    @MainActor func testDictionaryDoesNotSendSearchResultsToAnkiBeforeAdding() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki(["Expression": "{expression}"], server: server) {
            let page = try await addFromPopup("猫", reading: "ねこ", server: server, localChecks: true)
            XCTAssertTrue(server.requests("canAddNotesWithErrorDetail").isEmpty)
            XCTAssertEqual(server.requests("addNote").count, 1)
            XCTAssertEqual(page.mine, "✓")
        }
    }

    /// Taps + on the word and returns the two buttons as they are right after the card was added.
    @MainActor private func addFromPopup(_ word: String, reading: String, server: StandIn, localChecks: Bool = false) async throws -> (audio: String, mine: String) {
        let sources = String(decoding: try JSONEncoder().encode(["\(server.base)/source?term={term}&reading={reading}"]), as: UTF8.self)
        let content = """
        <script>
            window.audioSources = \(sources);
            window.needsAudio = \(AnkiManager.shared.needsAudio);
            window.canMine = true;
            window.allowDupes = false;
            window.useAnkiConnect = true;
        </script>
        <div id="entries-container"></div>
        """
        let popup = PopupWebView(content: content, position: .zero, clearSelection: false, lookupEntries: [[
            "expression": word, "reading": reading, "matched": word, "rules": [], "frequencies": [], "pitches": [],
            "glossaries": [["dictionary": "First", "content": "Definition"]],
        ]], onMine: { content in
            await AnkiManager.shared.addNote(content: content, context: MiningContext(sentence: word, documentTitle: nil, coverURL: nil))
        })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: popup.environment(\.localAnkiDuplicateChecks, localChecks))
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func findWebView(_ view: UIView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            return view.subviews.lazy.compactMap { findWebView($0) }.first
        }
        for _ in 0..<800 {
            if let web = findWebView(window),
               (try? await web.evaluateJavaScript("document.querySelector('.mine-button')?.disabled === false")) as? Bool == true {
                let result = try await web.callAsyncJavaScript("""
                const mine = document.querySelector('.mine-button'), audio = document.querySelector('.audio-button');
                let reported = audio.textContent;
                new MutationObserver(() => { if (audio.textContent === '✕') reported = '✕'; }).observe(audio, {childList: true});
                mine.click();
                for (let n = 0; n < 1000 && !mine.classList.contains('duplicate'); n++) await new Promise(done => setTimeout(done, 10));
                return [reported, mine.textContent];
                """, contentWorld: .page) as? [String]
                let texts = try XCTUnwrap(result)
                return (texts[0], texts[1])
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The popup never offered to add the word")
        return ("", "")
    }

    @MainActor func testAutomaticEnglishDefinitionAndUnrecognizedAnswerFields() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki([:], server: server) {
            let anki = AnkiManager.shared
            anki.selectedNoteType = nil
            let unknown = AnkiNoteType(name: "Japanese", fields: ["Word", "My answer"])
            let known = AnkiNoteType(name: "Vocabulary", fields: ["Word", "English Definition"])
            let models = [unknown, known]
            anki.applyFetchedOptions(decks: ["Japanese"], noteTypes: models)
            XCTAssertEqual(anki.selectedNoteType, unknown.name)
            XCTAssertFalse(anki.canAddNotes)
            XCTAssertTrue(anki.shouldSuggestAnswer)
            let context = MiningContext(sentence: "星が光る", documentTitle: nil, coverURL: nil)
            let content = ["expression": "星", "glossary": "star"]
            let blocked = await anki.addNote(content: content, context: context)
            XCTAssertFalse(blocked.added)
            XCTAssertTrue(server.requests("addNote").isEmpty)

            anki.selectModel(known.name)
            XCTAssertTrue(anki.canAddNotes)
            XCTAssertFalse(anki.shouldSuggestAnswer)
            let card = await anki.addNote(content: content, context: context)
            XCTAssertTrue(card.added)
            let note = try XCTUnwrap(server.requests("addNote").first?["note"] as? [String: Any])
            XCTAssertEqual(note["fields"] as? [String: String], ["Word": "星", "English Definition": "star"])

            Self.configureMatchingMobileCollection()
            anki.selectModel(unknown.name)
            let mobile = await anki.addNote(content: content, context: context, openAnkiMobile: { _ in
                XCTFail("Opened AnkiMobile with no mapped answer or word")
                return true
            })
            XCTAssertEqual(mobile.status, .unconfirmed)
            anki.editField("Word", value: "{expression}")
            anki.applyFetchedOptions(decks: ["Japanese"], noteTypes: models)
            XCTAssertTrue(anki.canAddNotes)
            XCTAssertTrue(anki.shouldSuggestAnswer)
            XCTAssertEqual(anki.fieldMappings, ["Word": "{expression}"])
            anki.editField("My answer", value: "{document-title}")
            XCTAssertTrue(anki.shouldSuggestAnswer)
            // Anki shows fields as HTML, where a bare < hides the rest of a sentence.
            anki.editField("My answer", value: "{sentence}|{sentence-furigana}|{document-title}")
            let typed = MiningContext(sentence: "猫 <3 & 犬", documentTitle: "Q&A <1>", coverURL: nil)
            for (matched, sentence) in [("犬", "猫 &lt;3 &amp; <b>犬</b>"), ("<3", "猫 <b>&lt;3</b> &amp; 犬"), ("", "猫 &lt;3 &amp; 犬")] {
                let url = try XCTUnwrap(anki.ankiMobileURL(content: ["expression": "猫", "matched": matched], context: typed,
                                                           deck: "Japanese", noteType: unknown.name))
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertEqual(items?.first { $0.name == "fldMy answer" }?.value, sentence + "|猫 &lt;3 &amp; 犬|Q&amp;A &lt;1&gt;")
            }
            anki.editField("My answer", value: "{reading}")
            XCTAssertFalse(anki.shouldSuggestAnswer)
        }
    }

    @MainActor func testDeckChoiceFillsExpandedLapisAndExportsTwoSounds() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki([:], server: server) {
            let anki = AnkiManager.shared
            anki.selectedNoteType = nil
            anki.selectedDeck = nil
            let expanded = AnkiNoteType(name: "Mining ig · Lapis", fields: [
                "Expression", "ExpressionFurigana", "ExpressionReading", "ExpressionAudio",
                "SelectionText", "MainDefinition", "DefinitionPicture", "Sentence", "SentenceFurigana",
                "SentenceAudio", "Picture", "Glossary", "Hint", "IsWordAndSentenceCard", "IsClickCard",
                "IsSentenceCard", "PitchPosition", "PitchCategories", "Frequency", "FreqSort", "MiscInfo",
                "SentenceTranslation", "SentenceDisplay", "WordTranslation", "MiningCheck"
            ])
            let lapis = AnkiNoteType(name: "Lapis", fields: Array(expanded.fields.prefix(21)))
            let models = [lapis, AnkiManager.audioNote, expanded]
            anki.applyFetchedOptions(decks: ["Other", "Mining ig"], noteTypes: models)
            XCTAssertEqual(anki.fieldMappings, AnkiManager.audioFields)
            anki.selectDeck("Mining ig")
            XCTAssertEqual(anki.selectedNoteType, expanded.name)
            XCTAssertTrue(anki.canAddNotes && anki.needsAudio && anki.needsSasayakiAudio && anki.needsVideoPicture)
            let content = ["expression": "星", "reading": "ほし", "furiganaPlain": "星[ほし]",
                           "audio": "\(server.base)/word?id=1", "matched": "星",
                           "glossaryFirst": "star", "glossary": "star, planet", "freqHarmonicRank": "91"]
            let context = MiningContext(sentence: "星が光る", documentTitle: "Example", coverURL: nil,
                                        sasayakiAudioData: Data("clip".utf8))
            let card = await anki.addNote(content: content, context: context)
            XCTAssertTrue(card.added)
            XCTAssertFalse(card.lacksAudio)
            let note = try XCTUnwrap(server.requests("addNote").first?["note"] as? [String: Any])
            XCTAssertEqual(note["deckName"] as? String, "Mining ig")
            XCTAssertEqual(note["modelName"] as? String, expanded.name)
            let fields = try XCTUnwrap(note["fields"] as? [String: String])
            XCTAssertEqual(fields["Expression"], "星")
            XCTAssertEqual(fields["ExpressionReading"], "ほし")
            XCTAssertEqual(fields["ExpressionFurigana"], "星[ほし]")
            XCTAssertEqual(fields["MainDefinition"], "star")
            XCTAssertEqual(fields["WordTranslation"], "star")
            XCTAssertEqual(fields["Glossary"], "star, planet")
            XCTAssertEqual(fields["SentenceDisplay"], "<b>星</b>が光る")
            XCTAssertNil(fields["SentenceTranslation"])
            XCTAssertNil(fields["MiningCheck"])
            XCTAssertEqual(fields["FreqSort"], "91")
            XCTAssertTrue(fields["ExpressionAudio"]?.hasPrefix("[sound:seiun_audio_") == true)
            XCTAssertTrue(fields["SentenceAudio"]?.hasPrefix("[sound:seiun_sasayaki_") == true)
            Self.configureMatchingMobileCollection()
            XCTAssertFalse(anki.hasUnsupportedMobileAudioMapping)
            let mobile = try XCTUnwrap(anki.ankiMobileURL(content: content, context: context,
                                                          deck: "Mining ig", noteType: expanded.name))
            let items = try XCTUnwrap(URLComponents(url: mobile, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertTrue(items.first { $0.name == "fldExpressionAudio" }?.value?.hasSuffix(".mp3") == true)
            XCTAssertTrue(items.first { $0.name == "fldSentenceAudio" }?.value?.hasSuffix(".m4a") == true)
            anki.selectModel(lapis.name)
            XCTAssertTrue(anki.needsVideoPicture)
            XCTAssertEqual(anki.fieldMappings["ExpressionAudio"], "{audio}")
            XCTAssertEqual(anki.fieldMappings["SentenceAudio"], "{sasayaki-audio}")
            XCTAssertNil(anki.fieldMappings["WordTranslation"])
        }
    }

    @MainActor func testManualFieldsSurviveDeckChangeRefreshSavedHistoryAndResetToEmpty() throws {
        let saved = Settings()
        defer { saved.restore() }
        let anki = AnkiManager.shared
        let a = AnkiNoteType(name: "Custom", fields: ["Expression", "Meaning"])
        let b = AnkiNoteType(name: "Lapis", fields: ["Expression", "SentenceAudio"])
        anki.mappingHistory = AnkiMappingHistory()
        anki.availableNoteTypes = [a, b]
        anki.availableDecks = ["Other", "Mining ig"]
        anki.selectedNoteType = a.name
        anki.fieldMappings = ["Expression": "{single-glossary-old}"]
        anki.selectDeck("Mining ig")
        XCTAssertEqual(anki.selectedNoteType, a.name)
        XCTAssertEqual(anki.suggestedModel, b.name)
        anki.selectModel(b.name)
        XCTAssertEqual(anki.fieldMappings["Expression"], "{expression}")
        anki.editField("Expression", value: "")
        anki.editField("SentenceAudio", value: " ")
        anki.applyFetchedOptions(decks: anki.availableDecks, noteTypes: [b, a])
        XCTAssertTrue(anki.fieldMappings.isEmpty)
        anki.updateHandlebar(old: "old", new: "new")
        anki.selectModel(a.name)
        let url = try BookStorage.getAppDirectory().appendingPathComponent("anki_config.json")
        let config = try JSONDecoder().decode(AnkiConfig.self, from: Data(contentsOf: url))
        anki.mappingHistory = try XCTUnwrap(config.mappingHistory)
        XCTAssertEqual(anki.fieldMappings, ["Expression": "{single-glossary-new}"])
        anki.fillEmptyFields()
        XCTAssertEqual(anki.fieldMappings, ["Expression": "{single-glossary-new}", "Meaning": "{glossary}"])
        anki.selectModel(b.name)
        anki.selectModel(b.name)
        XCTAssertTrue(anki.fieldMappings.isEmpty)
        XCTAssertFalse(anki.canAddNotes)
        anki.fillEmptyFields()
        XCTAssertEqual(anki.fieldMappings, ["Expression": "{expression}", "SentenceAudio": "{sasayaki-audio}"])
    }

    @MainActor func testMissingDeckRequiresExplicitChoiceAcrossRefreshAndRestart() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        let fields = ["Expression": "{expression}", "Meaning": "custom"]
        try await withAnki(fields, server: server) {
            let anki = AnkiManager.shared
            let models = anki.availableNoteTypes
            anki.applyFetchedOptions(decks: ["Default", "Other"], noteTypes: models)
            XCTAssertNil(anki.selectedDeck)
            XCTAssertFalse(anki.canAddNotes)
            XCTAssertEqual(anki.fieldMappings, fields)
            anki.save()
            let file = try BookStorage.getAppDirectory().appendingPathComponent("anki_config.json")
            let config = try JSONDecoder().decode(AnkiConfig.self, from: Data(contentsOf: file))
            anki.mappingHistory = try XCTUnwrap(config.mappingHistory)
            XCTAssertEqual(anki.mappingHistory.missingDeck, "Japanese")
            anki.applyFetchedOptions(decks: ["Other", "Default"], noteTypes: models)
            let blocked = await self.add("空", clip: nil)
            XCTAssertFalse(blocked.added)
            XCTAssertTrue(server.requests("addNote").isEmpty)
            anki.selectDeck("Other")
            XCTAssertTrue(anki.canAddNotes)
            XCTAssertEqual(anki.fieldMappings, fields)
            XCTAssertNil(anki.mappingHistory.missingDeck)
            let saved = await self.add("空", clip: nil)
            XCTAssertTrue(saved.added)
            let note = try XCTUnwrap(server.requests("addNote").first?["note"] as? [String: Any])
            XCTAssertEqual(note["deckName"] as? String, "Other")
        }
    }

    @MainActor func testIncompleteCatalogAndUnexpectedReplacementCannotWipeOrActivateMappings() {
        let saved = Settings()
        defer { saved.restore() }
        let anki = AnkiManager.shared
        let active = AnkiNoteType(name: "Custom", fields: ["Expression", "Meaning"])
        let other = AnkiNoteType(name: "Basic", fields: ["Front", "Back"])
        anki.mappingHistory = AnkiMappingHistory()
        anki.availableNoteTypes = [active]
        anki.availableDecks = ["Other"]
        anki.selectedNoteType = active.name
        anki.fieldMappings = ["Expression": "my template"]
        for fields in [[], [" "], ["Word", "Word"]] {
            anki.applyFetchedOptions(decks: ["Elsewhere"], noteTypes: [.init(name: active.name, fields: fields)])
            XCTAssertEqual(anki.availableDecks, ["Other"])
            XCTAssertEqual(anki.fieldMappings, ["Expression": "my template"])
        }
        anki.mappingHistory.inactive["Basic"] = ["Front": "previously saved"]
        anki.applyFetchedOptions(decks: ["Other"], noteTypes: [other])
        XCTAssertNil(anki.selectedNoteType)
        XCTAssertFalse(anki.canAddNotes)
        XCTAssertTrue(anki.fieldMappings.isEmpty)
        anki.applyFetchedOptions(decks: ["Other"], noteTypes: [other, active])
        anki.selectDeck("Other")
        XCTAssertNil(anki.selectedNoteType)
        anki.selectModel(other.name)
        XCTAssertEqual(anki.fieldMappings["Front"], "previously saved")
        anki.selectModel(active.name)
        XCTAssertEqual(anki.fieldMappings, ["Expression": "my template"])
        let unusual = AnkiNoteType(name: "Unusual", fields: ["Audio", "Meaning"])
        anki.availableNoteTypes.append(unusual)
        anki.selectModel(unusual.name)
        XCTAssertFalse(anki.canAddNotes)
        XCTAssertFalse(anki.needsAudio)
    }

    @MainActor func testLegacySettingsKeepHiddenAndPartialTemplates() throws {
        let json = """
        {"selectedDeck":"Other","selectedNoteType":"Basic","allowDupes":false,
         "fieldMappings":{"Front":"custom","SentenceAudio":"other"},
         "availableDecks":["Other"],"availableNoteTypes":[{"name":"Basic","fields":["Front","Back"]},
         {"name":"Lapis","fields":["Expression","SentenceAudio"]},{"name":"New","fields":["Front"]},
         {"name":"Extra","fields":["Front","Back","Audio"]}]}
        """
        let config = try JSONDecoder().decode(AnkiConfig.self, from: Data(json.utf8))
        XCTAssertNil(config.mappingHistory)
        let history = AnkiMappingHistory.legacy(config)
        XCTAssertFalse(history.automatic)
        XCTAssertEqual(history.inactive, ["Lapis": ["SentenceAudio": "other"], "Extra": ["Front": "custom"]])
    }

    /// Hand the actual VLC frame and extracted sentence to both transports. Never open a user's Anki.
    @MainActor static func checkVideoCard(_ video: VideoAnkiFields, audio supplied: Data?,
                                         source: VideoMiningContext, playback: VideoPlaybackController) async throws {
        let audio: Data
        if let supplied {
            audio = supplied
        } else {
            // The offline fixture has a silent video track. Still exercise both sound fields.
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
            try recording.write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let clip = try XCTUnwrap(SentenceAudioClip(start: 0, end: 0.16))
            let data = await clip.record(recording: file)
            audio = try XCTUnwrap(data)
        }
        let saved = Settings()
        defer { saved.restore(); LocalFileServer.shared.clearMedia() }
        let server = try await StandIn.start()
        defer { server.stop() }
        let anki = AnkiManager.shared
        anki.useAnkiConnect = true
        anki.selectedDeck = "Mining ig"
        let model = AnkiNoteType(name: "Mining ig · Lapis", fields: [
            "Expression", "ExpressionAudio", "Sentence", "SentenceAudio", "Picture", "DefinitionPicture", "Glossary"
        ])
        anki.selectedNoteType = model.name
        anki.availableNoteTypes = [model]
        let defaults = AnkiFieldMapper.automaticMappings(model.name, fields: model.fields)
        anki.fieldMappings = defaults
        anki.ankiConnectConfig = AnkiConnectConfig(url: "\(server.base)/anki", timeout: 5, duplicateScope: .collection, forceSync: false)
        anki.isAnkiConnectReachable = true
        let content = ["expression": "猫", "matched": "猫", "audio": "\(server.base)/word?id=1"]
        let context = MiningContext(sentence: video.sentence, documentTitle: "Example", coverURL: nil,
                                    sasayakiAudioData: audio, video: video)
        let picture = try XCTUnwrap(video.picture)
        XCTAssertTrue(anki.needsVideoPicture)
        let card = await anki.addNote(content: content, context: context)
        XCTAssertTrue(card.added && !card.lacksAudio && !card.pictureFailed)
        let note = try XCTUnwrap(server.requests("addNote").first?["note"] as? [String: Any])
        let fields = try XCTUnwrap(note["fields"] as? [String: String])
        XCTAssertNil(fields["DefinitionPicture"])
        let uploads = server.requests("storeMediaFile")
        XCTAssertEqual(uploads.count, 3)
        let expected = ["Picture": picture, "ExpressionAudio": Self.recording, "SentenceAudio": audio]
        for (field, bytes) in expected {
            let upload = try XCTUnwrap(uploads.first { $0["data"] as? String == bytes.base64EncodedString() })
            let filename = try XCTUnwrap(upload["filename"] as? String)
            XCTAssertEqual(fields[field], field == "Picture" ? "<img src=\"\(filename)\">" : "[sound:\(filename)]")
        }
        Self.configureMatchingMobileCollection()
        XCTAssertTrue(anki.needsVideoPicture)
        var draft: URL?
        let pending = await anki.addNote(content: content, context: context, openAnkiMobile: { url in
            await source.openAnkiMobile {
                draft = url
                playback.suspendForBackground()
                return true
            }
        })
        XCTAssertTrue(playback.isBackgroundSuspended)
        playback.restoreAfterBackground()
        XCTAssertTrue(source.isCurrent)
        XCTAssertEqual(pending.status, .pending)
        XCTAssertFalse(pending.lacksAudio || pending.pictureFailed)
        // A later draft must not replace the first frame or either sound before Anki fetches them.
        var later = context
        let newImage = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).jpegData(withCompressionQuality: 0.8) {
            UIColor.orange.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        later.video = VideoAnkiFields(sentence: "次", tokens: [], translation: nil, picture: newImage)
        let second = await anki.addNote(content: content, context: later, openAnkiMobile: { _ in true })
        XCTAssertEqual(second.status, .pending)
        let items = try XCTUnwrap(URLComponents(url: XCTUnwrap(draft), resolvingAgainstBaseURL: false)?.queryItems)
        for (field, bytes) in expected {
            let value = try XCTUnwrap(items.first { $0.name == "fld" + field }?.value)
            let link = try XCTUnwrap(URL(string: value))
            XCTAssertEqual(link.host, "localhost")
            let (body, response) = try await URLSession.shared.data(from: link)
            if field == "Picture" {
                XCTAssertEqual(link.pathExtension, "jpg")
                XCTAssertEqual(response.mimeType, "image/jpeg")
                XCTAssertNotNil(UIImage(data: body))
            } else {
                XCTAssertTrue(response.mimeType?.hasPrefix("audio/") == true)
                XCTAssertGreaterThan(try AVAudioPlayer(data: body).duration, 0)
            }
            XCTAssertEqual(body, bytes)
        }
        XCTAssertEqual(anki.fieldMappings, defaults)
        print("Verified video JPEG, pronunciation and \(supplied == nil ? "fixture" : "original video") audio through both Anki transports")
    }

    @MainActor func testCoverInMixedAndDedicatedFieldsDoesNotLeaveTemporaryLinks() async throws {
        let server = try await StandIn.start()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { server.stop(); try? FileManager.default.removeItem(at: file) }
        let bytes = Data("fixture cover".utf8)
        try bytes.write(to: file)
        let mappings = ["Expression": "{expression}", "Picture": "{book-cover}", "Back": "Book {book-cover}"]
        let content = ["expression": "本"]
        let context = MiningContext(sentence: "", documentTitle: nil, coverURL: file)
        try await withAnki(mappings, server: server) {
            let card = await AnkiManager.shared.addNote(content: content, context: context)
            XCTAssertTrue(card.added)
            let uploads = server.requests("storeMediaFile")
            XCTAssertEqual(uploads.count, 1)
            XCTAssertEqual(uploads.first?["data"] as? String, bytes.base64EncodedString())
            let name = try XCTUnwrap(uploads.first?["filename"] as? String)
            XCTAssertTrue(name.hasPrefix("seiun_cover_") && name.hasSuffix(".png"))
            let note = try XCTUnwrap(server.requests("addNote").last?["note"] as? [String: Any])
            let fields = try XCTUnwrap(note["fields"] as? [String: String])
            XCTAssertEqual(fields["Picture"], "<img src=\"\(name)\">")
            XCTAssertEqual(fields["Back"], "Book <img src=\"\(name)\">")
        }
        let saved = Settings()
        defer { saved.restore() }
        let anki = AnkiManager.shared
        anki.useAnkiConnect = false
        anki.availableNoteTypes = [AnkiNoteType(name: "Books", fields: ["Expression", "Back"])]
        anki.selectedNoteType = "Books"
        anki.fieldMappings = mappings.filter { $0.key != "Picture" }
        let url = try XCTUnwrap(anki.ankiMobileURL(content: content, context: context, deck: "Japanese", noteType: "Books"))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.first { $0.name == "fldBack" }?.value?.trimmingCharacters(in: .whitespaces), "Book")
        XCTAssertTrue(anki.needsSeparatePictureField("Back"))
    }

    @MainActor func testVideoFrameTemplatesAndFailedUploads() async throws {
        let server = try await StandIn.start()
        defer { server.stop() }
        try await withAnki([:], server: server) {
            let anki = AnkiManager.shared
            let basic = AnkiNoteType(name: "Basic", fields: ["Front", "Back"])
            let lapis = AnkiNoteType(name: "Lapis", fields: ["Expression", "Picture", "Sentence", "ExpressionAudio", "SentenceAudio"])
            anki.availableNoteTypes = [basic, AnkiManager.audioNote, lapis]
            let content = ["expression": "猫", "audio": "\(server.base)/word?id=1", "glossary": "cat"]
            let video = VideoAnkiFields(sentence: "猫です", tokens: [], translation: nil, picture: Data("test frame".utf8))
            var context = MiningContext(sentence: video.sentence, documentTitle: nil, coverURL: nil,
                                        sasayakiAudioData: Self.recording, video: video)
            for (model, destination) in [(basic, "Back"), (AnkiManager.audioNote, "Sentence"), (lapis, "Picture")] {
                anki.selectedNoteType = model.name
                let defaults = AnkiFieldMapper.automaticMappings(model.name, fields: model.fields)
                anki.fieldMappings = defaults
                XCTAssertTrue(anki.needsVideoPicture)
                let card = await anki.addNote(content: content, context: context)
                XCTAssertTrue(card.added && !card.lacksAudio)
                let note = try XCTUnwrap(server.requests("addNote").last?["note"] as? [String: Any])
                let fields = try XCTUnwrap(note["fields"] as? [String: String])
                let output = try XCTUnwrap(fields[destination])
                XCTAssertTrue(output.contains("<img src=\"seiun_frame_"))
                if model == basic {
                    XCTAssertTrue(output.contains("cat"))
                    XCTAssertEqual(output.components(separatedBy: "[sound:").count, 3)
                } else {
                    XCTAssertTrue(fields["Sentence"]?.contains("猫です") == true)
                }
                XCTAssertEqual(anki.fieldMappings, defaults)
            }
            anki.fieldMappings = ["Expression": "{expression}", "Sentence": "{sentence}<br>{video-screenshot}"]
            XCTAssertTrue(anki.needsVideoPicture)
            XCTAssertFalse(anki.needsSeparatePictureField("Sentence"))
            let custom = await anki.addNote(content: content, context: context)
            XCTAssertTrue(custom.added)
            let note = try XCTUnwrap(server.requests("addNote").last?["note"] as? [String: Any])
            let fields = try XCTUnwrap(note["fields"] as? [String: String])
            XCTAssertTrue(fields["Sentence"]?.hasPrefix("猫です<br><img src=") == true)
            Self.configureMatchingMobileCollection()
            XCTAssertFalse(anki.needsVideoPicture)
            XCTAssertTrue(anki.needsSeparatePictureField("Sentence"))
            anki.fieldMappings = ["Expression": "{expression}", "Picture": " {video-screenshot} "]
            XCTAssertTrue(anki.needsVideoPicture)
            XCTAssertFalse(anki.needsSeparatePictureField("Picture"))
            let draft = try XCTUnwrap(anki.ankiMobileURL(content: content, context: context,
                                                        deck: "Japanese", noteType: lapis.name))
            let fieldsForMobile = try XCTUnwrap(URLComponents(url: draft, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertTrue(fieldsForMobile.first(where: { $0.name == "fldPicture" })?.value?.hasSuffix(".jpg") == true)
            LocalFileServer.shared.clearMedia()
            context.video = VideoAnkiFields(sentence: "猫", tokens: [], translation: nil, picture: nil)
            let failed = await anki.addNote(content: content, context: context, openAnkiMobile: { _ in
                XCTFail("Missing picture must be retryable before a draft is opened")
                return false
            })
            XCTAssertTrue(failed.pictureFailed)
            anki.fieldMappings["Picture"] = nil
            XCTAssertFalse(anki.needsVideoPicture)
            let textOnly = await anki.addNote(content: content, context: context, openAnkiMobile: { _ in true })
            XCTAssertEqual(textOnly.status, .pending)
        }
        let full = try await StandIn.start(.ankiRefusesMedia)
        defer { full.stop() }
        try await withAnki(["Expression": "{expression}", "Picture": "{book-cover}"], server: full) {
            let video = VideoAnkiFields(sentence: "猫", tokens: [], translation: nil, picture: Data("test frame".utf8))
            let card = await AnkiManager.shared.addNote(content: ["expression": "猫"],
                context: MiningContext(sentence: "猫", documentTitle: nil, coverURL: nil, video: video))
            XCTAssertTrue(card.pictureFailed && !card.added)
            XCTAssertTrue(full.requests("addNote").isEmpty)
        }
    }

    // MARK: - Anki settings

    /// Transport parity tests use the same deck and field fixtures in both apps.
    @MainActor private static func configureMatchingMobileCollection() {
        let anki = AnkiManager.shared
        let fixture = anki.destination
        anki.useAnkiConnect = false
        anki.destination = fixture
    }

    @MainActor private struct Settings {
        let settings = AnkiManager.shared.savedSettings
        let reachable = AnkiManager.shared.isAnkiConnectReachable
        let config = AnkiManager.shared.ankiConnectConfig
        let words = AnkiManager.shared.savedWords
        let configFile = try? Data(contentsOf: BookStorage.getAppDirectory().appendingPathComponent("anki_config.json"))
        let wordsFile = try? Data(contentsOf: BookStorage.getAppDirectory().appendingPathComponent("anki_words.json"))

        func restore() {
            let anki = AnkiManager.shared
            anki.restore(settings)
            anki.ankiConnectConfig = config
            anki.savedWords = words
            anki.isAnkiConnectReachable = reachable
            if let settings = try? BookStorage.getAppDirectory().appendingPathComponent("anki_config.json") {
                if let configFile { try? configFile.write(to: settings) } else { try? FileManager.default.removeItem(at: settings) }
            }
            guard let file = try? BookStorage.getAppDirectory().appendingPathComponent("anki_words.json") else { return }
            if let wordsFile { try? wordsFile.write(to: file) } else { try? FileManager.default.removeItem(at: file) }
        }
    }

    @MainActor private func withAnki(_ mappings: [String: String], server: StandIn, _ body: () async throws -> Void) async throws {
        let saved = Settings(); defer { saved.restore() }
        let anki = AnkiManager.shared
        anki.useAnkiConnect = true
        anki.mappingHistory = AnkiMappingHistory()
        anki.selectedDeck = "Japanese"; anki.selectedNoteType = "Lapis"; anki.fieldMappings = mappings
        let fields = ["Expression"] + mappings.keys.filter { $0 != "Expression" }.sorted()
        anki.availableNoteTypes = [AnkiNoteType(name: "Lapis", fields: fields)]
        anki.savedWords = []; anki.allowDupes = false
        anki.ankiConnectConfig = AnkiConnectConfig(url: "\(server.base)/anki", timeout: 5, duplicateScope: .collection, forceSync: false)
        // Most cases start with a configured model. Connection cases explicitly fetch a new catalog.
        anki.isAnkiConnectReachable = true
        try await body()
    }
}

/// One local server for the audio source, its recordings and AnkiConnect.
@MainActor private final class StandIn {
    enum Failure {
        case renameWordAudio, noRecording, missingFile, pageInsteadOfSound, messageInsteadOfSound, corruptAudio, recordingCalledText, ankiRefusesMedia, ankiHangsUp
        case oldVersion, invalidVersion, badModelFields, duplicate, invalidFields
    }
    var onAction: ((String) -> Void)?
    var beforeNextReply: (@MainActor () async -> Void)?
    var loseNextAddReply = false
    var lapisFields: [String]?
    private var acceptedExpressions = Set<String>()

    private let listener: NWListener
    private let failure: Failure?
    private var actions: [(name: String, params: [String: Any])] = []
    private(set) var paths: [String] = []
    var base: String { "http://localhost:\(listener.port?.rawValue ?? 0)" }

    func requests(_ action: String) -> [[String: Any]] { actions.filter { $0.name == action }.map(\.params) }
    func stop() { listener.cancel() }

    static func start(_ failure: Failure? = nil) async throws -> StandIn {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let server = StandIn(try NWListener(using: parameters), failure)
        server.listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            Task { @MainActor in server.receive(connection, Data()) }
        }
        server.listener.start(queue: .main)
        for _ in 0..<500 where server.listener.port?.rawValue ?? 0 == 0 || server.listener.state != .ready {
            try await Task.sleep(for: .milliseconds(10))
        }
        return server
    }

    private init(_ listener: NWListener, _ failure: Failure?) { self.listener = listener; self.failure = failure }

    private func receive(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
            Task { @MainActor in
                guard let data, !data.isEmpty, error == nil else { connection.cancel(); return }
                let all = received + data
                guard let end = all.range(of: Data("\r\n\r\n".utf8)) else { self.receive(connection, all); return }
                let head = String(decoding: all[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let length = head.first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
                let body = all[end.upperBound...]
                guard body.count >= length else { self.receive(connection, all); return }
                let path = head[0].split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let reply = self.reply(path, Data(body))
                if let before = self.beforeNextReply {
                    self.beforeNextReply = nil
                    await before()
                }
                if self.failure == .ankiHangsUp, path.hasPrefix("/anki") { connection.cancel(); return }
                if self.loseNextAddReply, self.actions.last?.name == "addNote" {
                    self.loseNextAddReply = false
                    connection.cancel()
                    return
                }
                let header = "HTTP/1.1 \(reply.status)\r\nContent-Type: \(reply.type)\r\nContent-Length: \(reply.body.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8) + reply.body, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }

    private func reply(_ path: String, _ body: Data) -> (status: String, type: String, body: Data) {
        paths.append(path)
        func json(_ value: Any) -> (String, String, Data) {
            ("200 OK", "application/json", (try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)) ?? Data())
        }
        if path.hasPrefix("/source") {
            return json(["type": "audioSourceList", "audioSources": failure == .noRecording ? [] : [["name": "Test", "url": "\(base)/word?id=1"]]])
        }
        if path.hasPrefix("/word") {
            if failure == .missingFile { return ("404 Not Found", "audio/mpeg", Data()) }
            if failure == .pageInsteadOfSound { return ("200 OK", "text/html; charset=utf-8", Data("<p>Not found</p>".utf8)) }
            if failure == .messageInsteadOfSound { return ("200 OK", "text/plain", Data("見つかりません".utf8)) }
            if failure == .corruptAudio { return ("200 OK", "audio/mpeg", Data(repeating: 71, count: 1024)) }
            return ("200 OK", failure == .recordingCalledText ? "text/plain" : "audio/wav", AnkiAudioTests.sample)
        }
        guard let request = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let action = request["action"] as? String else { return ("400 Bad Request", "text/plain", Data()) }
        let params = request["params"] as? [String: Any] ?? [:]
        actions.append((action, params))
        onAction?(action)
        func answer(_ result: Any) -> (String, String, Data) { json(["result": result, "error": NSNull()]) }
        switch action {
        case "version":
            if failure == .invalidVersion { return answer(NSNull()) }
            return answer(failure == .oldVersion ? 5 : 6)
        case "deckNames": return answer(["Default", "Japanese"])
        case "modelNames": return answer(lapisFields == nil ? ["Cloze", "Basic"] : ["Cloze", "Basic", "Lapis"])
        case "modelFieldNames":
            if params["modelName"] as? String == "Lapis", let lapisFields { return answer(lapisFields) }
            if params["modelName"] as? String == "Cloze" { return answer(["Text"]) }
            return answer(failure == .badModelFields ? [] : ["Front", "Back"])
        case "storeMediaFile":
            if failure == .renameWordAudio, (params["filename"] as? String)?.hasPrefix("seiun_audio_") == true {
                return answer("different.wav")
            }
            return failure == .ankiRefusesMedia ? json(["result": NSNull(), "error": "disk full"]) : answer(params["filename"] ?? "")
        case "canAddNotesWithErrorDetail":
            if let notes = params["notes"] as? [[String: Any]], notes.count == 3 {
                return answer([["canAdd": true], ["canAdd": false, "error": "duplicate"], ["canAdd": false, "error": "invalid field"]])
            }
            if failure == .invalidFields { return answer([["canAdd": false, "error": "model not found"]]) }
            let notes = params["notes"] as? [[String: Any]] ?? []
            return answer(notes.map { note -> [String: Any] in
                let fields = note["fields"] as? [String: String]
                let word = fields?["Expression"] ?? fields?["Front"]
                if failure == .duplicate || word.map(acceptedExpressions.contains) == true {
                    return ["canAdd": false, "error": "cannot create note because it is a duplicate"]
                }
                return ["canAdd": true]
            })
        case "addNote":
            if let note = params["note"] as? [String: Any],
               let fields = note["fields"] as? [String: String], let word = fields["Expression"] ?? fields["Front"],
               !acceptedExpressions.insert(word).inserted, failure == .duplicate {
                return json(["result": NSNull(), "error": "cannot create note because it is a duplicate"])
            }
            return answer(1_700_000_000_000)
        default: return answer(6)
        }
    }
}

private extension AnkiAudioTests {
    static var sample: Data { recording }
}
