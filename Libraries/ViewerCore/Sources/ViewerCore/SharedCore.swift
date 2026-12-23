// SPDX-License-Identifier: GPL-3.0-or-later
import CHoshiCore
import Foundation

/// Rules that Seiun for Android and iOS share. The app links the library. `tools/test-viewer-core.sh`
/// links it for the tests of this package.
public enum SharedCore {
    public struct Failure: Error {
        public let reason: String
    }

    private struct Request<Payload: Encodable>: Encodable {
        let operation: String
        let payload: Payload
    }

    private struct Reply<Value: Decodable>: Decodable {
        let value: Value?
        let error: String?
    }

    public static func call<Value: Decodable>(_ operation: String, _ payload: some Encodable) throws -> Value {
        let request = String(decoding: try JSONEncoder().encode(Request(operation: operation, payload: payload)), as: UTF8.self)
        guard let answer = hoshi_core_call(request) else { throw Failure(reason: "No response") }
        defer { hoshi_core_free(answer) }
        let data = Data(bytesNoCopy: answer, count: strlen(answer), deallocator: .none)
        let reply = try JSONDecoder().decode(Reply<Value>.self, from: data)
        guard let value = reply.value else { throw Failure(reason: reply.error ?? "Invalid response") }
        return value
    }
}

extension SharedCore {
    /// The core reads files as Base64, which is how `Data` is encoded.
    struct File: Encodable {
        var name = ""
        let base64: Data
    }

    struct Track: Decodable {
        let cues: [Cue]?
        let problem: Problem?
    }

    struct Problem: Decodable {
        let file: String
        let reason: String
        let cue: Int?
    }

    struct Cue: Codable, Sendable {
        let startMs: Int
        let endMs: Int
        /// Seconds as text, where they are not the milliseconds divided by 1000. Saved IDs contain them.
        var start: String?
        var end: String?
        let text: String
        var readings: [SubtitleReading]?
        var translation: String?
        var number: Int?
        var ordinal: Int?
        var identity: String?

        init(_ cue: SubtitleCue) {
            func milliseconds(_ seconds: Double) -> Int {
                seconds.isFinite ? Int((min(max(seconds, 0), 36_000_000) * 1000).rounded()) : 0
            }
            startMs = milliseconds(cue.start)
            endMs = milliseconds(cue.end)
            text = cue.text
            readings = cue.readings ?? []
        }

        var cue: SubtitleCue {
            func seconds(_ exact: String?, _ milliseconds: Int) -> Double {
                exact.flatMap(Double.init) ?? Double(milliseconds) / 1000
            }
            return SubtitleCue(start: seconds(start, startMs), end: seconds(end, endMs), text: text,
                               ordinal: ordinal ?? 0, readings: readings, identity: identity)
        }
    }

    struct Text: Decodable {
        let text: String
        let readings: [SubtitleReading]
    }

    private struct Read: Encodable {
        let source: File
        let translation: File?
        let imported: Bool
    }

    static func read(_ source: File, translation: Data? = nil, imported: Bool = false) throws -> Track {
        try call("subtitles.read", Read(source: source, translation: translation.map { File(base64: $0) }, imported: imported))
    }

    private struct Write: Encodable {
        let cues: [Cue]
        let translated: Bool
    }

    static func write(_ cues: [Cue], translated: Bool) -> String {
        // Never expected to fail. An empty file is refused wherever it is read.
        (try? call("subtitles.write", Write(cues: cues, translated: translated))) ?? ""
    }
}
