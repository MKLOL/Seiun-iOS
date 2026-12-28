// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import Foundation
import VideoSnapshot
import VLCKit

/// Decode only the selected sentence, independently of the visible player. VLC
/// can start before a requested keyframe and finish after the stop time. Use
/// native packet timestamps for slicing, then convert to the card's M4A format.
@MainActor enum VideoSentenceDecoder {
    private(set) static var busy = false
    private static let library = VLCLibrary(options: [
        "--quiet", "--aout=adummy,none", "--vout=dummy,none", "--no-video",
        "--no-sout-keep", "--no-play-and-pause", "--no-metadata-network-access"
    ])

    static func extract(_ source: URL, clip: SentenceAudioClip, selection: Int?,
                        lookaheadBlocks: UInt32, to output: URL) async throws {
        try Task.checkCancellation()
        // One decoder at a time. A second card saved meanwhile waits for its sentence.
        while busy { try await Task.sleep(for: .milliseconds(20)) }
        let start = clip.range.start.seconds, end = clip.range.end.seconds
        guard source.isFileURL, selection.map({ (0...255).contains($0) }) ?? true,
              let samples = HMPCMCreate(start, end, lookaheadBlocks) else { throw SpeechTranscriptionError.unreadableAudio }
        let capture = Capture(samples)
        busy = true
        defer { busy = false }
        try await withTaskCancellationHandler {
            guard let decoder = HMVLCExportCreate(library.instance, samples, source.absoluteString,
                                                   ":start-time=\(max(0, start - 0.5))", ":stop-time=\(end + 0.5)",
                                                   Int32(selection ?? -1)) else {
                throw SpeechTranscriptionError.unreadableAudio
            }
            let session = Session(decoder)
            do {
                try Task.checkCancellation()
                guard HMVLCExportStart(decoder) == 0 else { throw SpeechTranscriptionError.unreadableAudio }
                let began = ContinuousClock.now
                var active = false
                while true {
                    try Task.checkCancellation()
                    let state = HMVLCExportState(decoder)
                    let status = HMPCMGetStatus(samples)
                    active = active || status.callbackCount > 0 || (state != 0 && state != 4)
                    guard state != 6, !status.failed else { throw SpeechTranscriptionError.unreadableAudio }
                    if status.reachedEnd || (active && state == 4) { break }
                    guard began.duration(to: .now) < .seconds(active ? 30 : 5) else {
                        throw SpeechTranscriptionError.unreadableAudio
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
            } catch {
                await session.destroy()
                throw error
            }
            await session.destroy()
            try Task.checkCancellation()
            try await capture.encode(to: output, clip: clip)
        } onCancel: {
            capture.cancel()
        }
    }

    // Start on the main actor before any stop. Release joins VLC's decoder on
    // a worker, even on cancellation, before dropping the source's file grant.
    private nonisolated final class Session: @unchecked Sendable {
        let pointer: OpaquePointer
        init(_ pointer: OpaquePointer) { self.pointer = pointer }
        @concurrent func destroy() async { HMVLCExportDestroy(pointer) }
    }

    // Only the atomic cancel flag is set concurrently. The closure above
    // retains this owner until the callbacks stop and encoding has finished.
    private nonisolated final class Capture: @unchecked Sendable {
        let pointer: OpaquePointer
        init(_ pointer: OpaquePointer) { self.pointer = pointer }
        func cancel() { HMPCMCancel(pointer) }
        deinit { HMPCMDestroy(pointer) }

        @concurrent func encode(to output: URL, clip: SentenceAudioClip) async throws {
            let state = HMPCMGetStatus(pointer)
            guard let pcm = HMPCMValidatedSamples(pointer, clip.lead, clip.tail),
                  let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(state.sampleRate),
                                             channels: 2, interleaved: true),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096),
                  let destination = buffer.int16ChannelData?[0] else { throw SpeechTranscriptionError.unreadableAudio }
            // Keep the full native sample rate through the slice. AVFoundation
            // converts high-rate sources for AAC only after the bounds are known.
            let source = output.deletingPathExtension().appendingPathExtension("caf")
            defer { try? FileManager.default.removeItem(at: source) }
            do {
                let file = try AVAudioFile(forWriting: source, settings: format.settings,
                                           commonFormat: .pcmFormatInt16, interleaved: true)
                for start in stride(from: 0, to: state.frames, by: Int(buffer.frameCapacity)) {
                    try Task.checkCancellation()
                    let count = min(state.frames - start, Int(buffer.frameCapacity))
                    buffer.frameLength = AVAudioFrameCount(count)
                    destination.update(from: pcm.advanced(by: start * 2), count: count * 2)
                    try file.write(from: buffer)
                }
            }
            guard let exporter = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetAppleM4A)
            else { throw SpeechTranscriptionError.unreadableAudio }
            try await exporter.export(to: output, as: .m4a)
        }
    }
}
