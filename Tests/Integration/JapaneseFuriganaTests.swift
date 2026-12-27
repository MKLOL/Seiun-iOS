import AVFoundation
import XCTest
@testable import Sui_Manga

nonisolated final class JapaneseFuriganaTests: XCTestCase {
    func testKanaLatinNumbersAndPunctuationNeedNoRuby() throws {
        XCTAssertEqual(try JapaneseFurigana.annotations(for: "ひらがな、カタカナとコーヒー。ABC 123 😀！？"), [])
        XCTAssertEqual(try JapaneseFurigana.annotations(for: ""), [])
    }

    func testJapaneseSentenceKeepsContextAndDictionaryTapOffsets() throws {
        let text = "今日は学校に行きます。"
        let annotations = try JapaneseFurigana.annotations(for: text)
        let readings = Dictionary(uniqueKeysWithValues: annotations.map {
            ((text as NSString).substring(with: NSRange(location: $0.start, length: $0.length)), $0.reading)
        })
        XCTAssertEqual(readings["今日"], "きょう")
        XCTAssertEqual(readings["学校"], "がっこう")
        XCTAssertEqual(readings["行き"], "いき")
        XCTAssertEqual(annotations.map(\.start), annotations.map(\.start).sorted())
    }

    func testKanjiOnlyTermsUseJapaneseReadingsWithoutKanaLanguageHints() throws {
        for (text, reading) in [("中国", "ちゅうごく"), ("東京", "とうきょう"), ("今日", "きょう"), ("本", "ほん")] {
            XCTAssertEqual(try JapaneseFurigana.annotations(for: text),
                [RubyAnnotation(start: 0, length: (text as NSString).length, reading: reading)])
        }
    }

    func testEmojiAndDecomposedKanaDoNotShiftOriginalUTF16Ranges() throws {
        let text = "😀か\u{3099}、本を読む。"
        let annotations = try JapaneseFurigana.annotations(for: text)
        let book = try XCTUnwrap(annotations.first { $0.reading == "ほん" })
        XCTAssertEqual(book.start, 5)
        XCTAssertEqual(book.length, 1)
        XCTAssertEqual((text as NSString).substring(with: NSRange(location: book.start, length: book.length)), "本")
        let read = try XCTUnwrap(annotations.first { $0.reading == "よむ" })
        XCTAssertEqual((text as NSString).substring(with: NSRange(location: read.start, length: read.length)), "読む")
    }

    func testLongVowelTranscriptionProducesKanaWithoutLatinOrCombiningMarks() throws {
        let text = "珈琲を飲む。"
        let annotations = try JapaneseFurigana.annotations(for: text)
        let coffee = try XCTUnwrap(annotations.first {
            (text as NSString).substring(with: NSRange(location: $0.start, length: $0.length)) == "珈琲"
        })
        XCTAssertEqual(coffee.reading, "こおひい")
        XCTAssertEqual(annotations.last?.reading, "のむ")
    }

    func testOversizedInputIsNotPartiallyAnnotated() throws {
        let text = String(repeating: "本", count: JapaneseFurigana.maximumUTF16Length + 1)
        XCTAssertTrue(try JapaneseFurigana.annotations(for: text).isEmpty)
    }

    func testCancelledWorkDoesNotReturnReadings() async throws {
        let task = Task.detached { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try JapaneseFurigana.annotations(for: "今日は学校に行きます。")
                return false
            } catch is CancellationError { return true }
            catch { return false }
        }
        let cancelled = await task.value
        XCTAssertTrue(cancelled)
    }
}

nonisolated final class JapanesePronunciationTests: XCTestCase {
    @MainActor func testReadingWinsAndMissingReadingUsesJapaneseSpelling() {
        XCTAssertEqual(JapanesePronunciation.spokenText(expression: "生物", reading: "  なまもの\n"), "なまもの")
        XCTAssertEqual(JapanesePronunciation.spokenText(expression: "今日", reading: " \n"), "今日")
        XCTAssertEqual(JapanesePronunciation.spokenText(expression: "図書館", reading: nil), "図書館")
        XCTAssertNil(JapanesePronunciation.spokenText(expression: " ", reading: ""))
        XCTAssertNil(JapanesePronunciation.spokenText(expression: String(repeating: "字", count: 257), reading: nil))
    }

    @MainActor func testCancelledWordProducesNoRecording() async {
        let task = Task { await JapanesePronunciation.recording(expression: "今日", reading: "きょう") }
        task.cancel()
        let data = await task.value
        XCTAssertNil(data)
    }

    @MainActor func testConcurrentWordsProduceDistinctPlayableM4ARecordings() async throws {
        guard let voice = AVSpeechSynthesisVoice(language: "ja-JP"),
              voice.identifier.hasPrefix("com.apple."), !voice.voiceTraits.contains(.isPersonalVoice)
        else { throw XCTSkip("No Apple Japanese voice on this device") }
        async let first = JapanesePronunciation.recording(expression: "今日", reading: "きょう")
        async let second = JapanesePronunciation.recording(expression: "図書館", reading: nil)
        let (a, b) = await (first, second)
        let recordings = try [XCTUnwrap(a), XCTUnwrap(b)]
        XCTAssertNotEqual(recordings[0], recordings[1])
        for data in recordings {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
            defer { try? FileManager.default.removeItem(at: url) }
            try data.write(to: url)
            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 96_000))
            try file.read(into: pcm)
            XCTAssertGreaterThan(pcm.frameLength, 0)
            let channel = try XCTUnwrap(pcm.floatChannelData?[0])
            let samples = UnsafeBufferPointer(start: channel, count: Int(pcm.frameLength))
            XCTAssertTrue(samples.contains { abs($0) > 0.01 })
        }
    }
}

extension JapanesePronunciationTests {
    /// Feed the real AAC writer directly. No installed voice, playback, or callback timing assumptions.
    @MainActor func testSpeechFileFinishesOnceAndKeepsTheLastAudioBlock() async throws {
        enum End { case delegate, zero }
        let endings: [[End]] = [[.delegate], [.zero], [.delegate, .zero], [.zero, .delegate]]
        let synth = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: "きょう")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192))
        let zero = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
        zero.frameLength = 0
        block.frameLength = block.frameCapacity
        let samples = try XCTUnwrap(block.floatChannelData?[0])
        let frames = Int(block.frameLength)

        for ending in endings {
            let sink = JapanesePronunciation.SpeechFile()
            defer { sink.close() }
            // Only the last of three equal blocks contains sound.
            for i in 0..<frames { samples[i] = 0 }
            sink.append(block)
            sink.append(block)
            for i in 0..<frames { samples[i] = (i / 24).isMultiple(of: 2) ? 0.4 : -0.4 }
            sink.append(block)
            for signal in ending {
                switch signal {
                case .delegate: sink.speechSynthesizer(synth, didFinish: utterance)
                case .zero: sink.append(zero)
                }
            }
            let count = await publishedFiles(sink)
            XCTAssertEqual(count, 1, "\(ending)")
            let file = try AVAudioFile(forReading: sink.url)
            XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32_768))
            try file.read(into: pcm)
            file.close()
            let decoded = Int(pcm.frameLength)
            XCTAssertLessThanOrEqual(abs(decoded - 3 * frames), 1024, "\(ending)")
            let channel = try XCTUnwrap(pcm.floatChannelData?[0])
            let audibleTail = withExtendedLifetime(pcm) {
                UnsafeBufferPointer(start: channel, count: decoded).suffix(frames / 2).contains { abs($0) > 0.1 }
            }
            XCTAssertTrue(audibleTail, "\(ending)")
            sink.close()
            sink.append(block)
            XCTAssertFalse(FileManager.default.fileExists(atPath: sink.url.path), "\(ending)")
        }
    }

    @MainActor func testSpeechFileDoesNotPublishAnEmptyUtterance() async {
        let sink = JapanesePronunciation.SpeechFile()
        defer { sink.close() }
        sink.speechSynthesizer(AVSpeechSynthesizer(), didFinish: AVSpeechUtterance(string: ""))
        let count = await publishedFiles(sink)
        XCTAssertEqual(count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sink.url.path))
    }

    @MainActor private func publishedFiles(_ sink: JapanesePronunciation.SpeechFile) async -> Int {
        // Completion should already be buffered. Bound a regression that leaves the stream open.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(3))
            XCTFail("Speech output stream did not finish")
            sink.finished.finish()
        }
        defer { watchdog.cancel() }
        var count = 0
        for await _ in sink.events { count += 1 }
        return count
    }
}
