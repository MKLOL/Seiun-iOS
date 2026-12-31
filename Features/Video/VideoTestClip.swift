//
//  VideoTestClip.swift
//  Hoshi Reader
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#if DEBUG
import AVFoundation

/// A generated clip for automation: grey frames that brighten over time, H.264 in an MP4.
/// Nobody's video is needed to test the player.
///
/// Frames are written in display order at an ordinary frame rate. A slow clip with reordered
/// frames reaches VLC's output later than its clock allows, and VLC drops nearly all of them.
/// The default size is whole 16-pixel blocks, so the encoder adds no padding rows. In the
/// simulator VLC draws that padding: 1920x1080 is shown as its coded 1920x1088, about 0.8%
/// narrower than its place, and 320x180 as 320x192.
nonisolated enum VideoTestClip {
    static func write(to url: URL, seconds: Int, width: Int = 256, height: Int = 144, framesPerSecond: Int32 = 24,
                      animateBrightness: Bool = false, keyframeIntervalSeconds: Int = 1) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false,
                                              AVVideoMaxKeyFrameIntervalKey: Int(framesPerSecond) * keyframeIntervalSeconds]])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        let frames = seconds * Int(framesPerSecond)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                try await Task.sleep(for: .milliseconds(5))
            }
            try Task.checkCancellation()
            // Reuse encoder buffers. Each 4K BGRA frame would otherwise allocate another 32 MB.
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                  let buffer else { throw CocoaError(.fileWriteUnknown) }
            CVPixelBufferLockBaseAddress(buffer, [])
            // The long seek fixture must visibly change between 100 ms samples.
            // A single ramp over 65 s can give the same pixel for half a second.
            let ramp = 2 * Int(framesPerSecond)
            let phase = animateBrightness ? abs(frame % (2 * ramp) - ramp) : frame
            let gray = 110 + 130 * phase / (animateBrightness ? ramp : frames)
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(gray), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: framesPerSecond)) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: framesPerSecond))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}
#endif
