// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import Synchronization

/// Last resort for a missing dictionary recording. The buffer API never plays
/// the word aloud and never needs access to the microphone.
@MainActor enum JapanesePronunciation {
    static func recording(expression: String, reading: String?) async -> Data? {
        guard !Task.isCancelled, let text = spokenText(expression: expression, reading: reading) else { return nil }
        return await render(text)
    }

    /// Prefer the dictionary's reading for ambiguous words. Without a reading,
    /// let the Japanese system voice interpret the original spelling.
    static func spokenText(expression: String, reading: String?) -> String? {
        for value in [reading, expression] {
            guard let value, value.utf16.prefix(257).count <= 256 else { continue }
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return nil
    }

    @concurrent private static func render(_ text: String) async -> Data? {
        guard let voice = AVSpeechSynthesisVoice(language: "ja-JP"),
              voice.language == "ja-JP", voice.identifier.hasPrefix("com.apple."),
              !voice.voiceTraits.contains(.isPersonalVoice), !Task.isCancelled else { return nil }

        let speech = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: readingForVoice(text))
        utterance.voice = voice
        let output = SpeechFile()
        speech.delegate = output
        // A missing voice asset may leave the synthesizer without a final buffer.
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            output.finished.finish()
        }
        defer {
            timeout.cancel()
            output.close()
        }
        speech.write(utterance) { @Sendable buffer in
            output.append(buffer)
        }
        for await _ in output.events {
            guard !Task.isCancelled else { break }
            return try? Data(contentsOf: output.url)
        }
        speech.stopSpeaking(at: .immediate)
        return nil
    }

    /// Use the same local Japanese tokenizer as the reader when there was
    /// no kana reading. Leave unknown spellings for the system voice.
    nonisolated static func readingForVoice(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.properties.isIdeographic }),
              let annotations = try? JapaneseFurigana.annotations(for: text), !annotations.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for ruby in annotations.reversed() {
            result.replaceCharacters(in: NSRange(location: ruby.start, length: ruby.length), with: ruby.reading)
        }
        return result as String
    }

    /// AVFoundation owns and reuses each buffer. Write it synchronously on
    /// the callback queue and serialize cleanup against a late callback.
    nonisolated final class SpeechFile: NSObject, AVSpeechSynthesizerDelegate, Sendable {
        struct State {
            var file: AVAudioFile?
            var closed = false
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("seiun-word-\(UUID()).m4a")
        let events: AsyncStream<Void>
        let finished: AsyncStream<Void>.Continuation
        private let state = Mutex(State())

        override init() {
            (events, finished) = AsyncStream<Void>.makeStream()
        }

        // Some system voices finish without writing a zero-length buffer (iOS 27.3).
        // Either signal can arrive first. Flush the file exactly once before publishing it.
        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            state.withLock { complete(&$0) }
        }

        private func complete(_ state: inout State) {
            guard !state.closed else { return }
            state.closed = true
            let recorded = state.file != nil
            state.file?.close()
            state.file = nil
            if recorded { finished.yield() }
            finished.finish()
        }

        func append(_ buffer: AVAudioBuffer) {
            state.withLock { state in
                guard !state.closed else { return }
                guard let pcm = buffer as? AVAudioPCMBuffer else {
                    state.closed = true
                    finished.finish()
                    return
                }
                guard pcm.frameLength > 0 else {
                    complete(&state)
                    return
                }
                do {
                    if state.file == nil {
                        let format = pcm.format
                        state.file = try AVAudioFile(forWriting: url, settings: [
                            AVFormatIDKey: kAudioFormatMPEG4AAC,
                            AVSampleRateKey: format.sampleRate,
                            AVNumberOfChannelsKey: Int(format.channelCount)
                        ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
                    }
                    try state.file?.write(from: pcm)
                } catch {
                    state.closed = true
                    finished.finish()
                }
            }
        }

        func close() {
            state.withLock {
                $0.closed = true
                $0.file = nil
            }
            try? FileManager.default.removeItem(at: url)
        }
    }
}
