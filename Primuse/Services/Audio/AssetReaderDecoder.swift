import AVFoundation
import Foundation
import PrimuseKit

/// Fallback decoder using AVAssetReader — handles more MP3 variants and formats
/// that AVAudioFile rejects (VBR, non-standard headers, etc.)
final class AssetReaderDecoder: Sendable {
    private let bufferFrameCount: AVAudioFrameCount = 8192

    func canDecode(url: URL) -> Bool {
        // Remote URLs: let AVFoundation handle format detection
        if url.scheme == "http" || url.scheme == "https" {
            // AVFoundation 自己发请求,没有公开的办法让它带上这个源站要求的自定义请求头:
            // 这种地址不接,交给会带头的下载式解码。
            return SourceCustomHeaderStore.shared.headers(for: url).isEmpty
        }
        let ext = url.pathExtension.lowercased()
        // AVAssetReader supports all formats that AVFoundation/CoreMedia can handle
        return ["mp3", "aac", "m4a", "alac", "flac", "wav", "aiff", "aif", "m4b", "caf"].contains(ext)
    }

    func fileInfo(for url: URL) async -> AudioFileInfo? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return nil }
        let secs = CMTimeGetSeconds(duration)
        guard secs.isFinite, secs > 0 else { return nil }

        var sampleRate = 44100.0
        var channelCount = 2

        if let tracks = try? await asset.load(.tracks) {
            for track in tracks where track.mediaType == .audio {
                if let descs = try? await track.load(.formatDescriptions) {
                    for desc in descs {
                        if let basic = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                            if basic.mSampleRate > 0 { sampleRate = basic.mSampleRate }
                            if basic.mChannelsPerFrame > 0 { channelCount = Int(basic.mChannelsPerFrame) }
                        }
                    }
                }
            }
        }

        return AudioFileInfo(
            duration: secs,
            sampleRate: sampleRate,
            channelCount: channelCount,
            format: url.pathExtension.uppercased()
        )
    }

    func decode(from url: URL, outputFormat: AVAudioFormat) -> AudioBufferStream {
        decode(from: url, outputFormat: outputFormat, startingAt: nil)
    }

    func decode(
        from url: URL,
        outputFormat: AVAudioFormat,
        startingAt startTime: TimeInterval?
    ) -> AudioBufferStream {
        AudioBufferStreamFactory.make { continuation in
            Task {
                do {
                    let asset = AVURLAsset(url: url)
                    let tracks = try await asset.load(.tracks)
                    guard let audioTrack = tracks.first(where: { $0.mediaType == .audio }) else {
                        continuation.finish(throwing: AudioDecoderError.decodingFailed("No audio track found"))
                        return
                    }

                    let reader = try AVAssetReader(asset: asset)
                    if let startTime,
                       startTime.isFinite,
                       startTime > 0 {
                        let assetDuration = try await asset.load(.duration)
                        let durationSeconds = CMTimeGetSeconds(assetDuration)
                        if durationSeconds.isFinite, durationSeconds > 0 {
                            let clampedStart = min(startTime, durationSeconds)
                            let timescale = max(assetDuration.timescale, 600)
                            reader.timeRange = CMTimeRange(
                                start: CMTime(
                                    seconds: clampedStart,
                                    preferredTimescale: timescale
                                ),
                                duration: CMTime(
                                    seconds: durationSeconds - clampedStart,
                                    preferredTimescale: timescale
                                )
                            )
                        }
                    }

                    let outputSettings: [String: Any] = [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: outputFormat.sampleRate,
                        AVNumberOfChannelsKey: outputFormat.channelCount,
                        AVLinearPCMBitDepthKey: 32,
                        AVLinearPCMIsFloatKey: true,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: true,
                    ]

                    let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: outputSettings)
                    output.alwaysCopiesSampleData = false
                    reader.add(output)

                    guard reader.startReading() else {
                        let errMsg = reader.error?.localizedDescription ?? "Failed to start reading"
                        plog("⚠️ AssetReader FAILED to start: \(errMsg) url=\(url.absoluteString.prefix(100))")
                        continuation.finish(throwing: AudioDecoderError.decodingFailed(errMsg))
                        return
                    }
                    plog("📖 AssetReader started: url=\(url.lastPathComponent) tracks=\(tracks.count)")
                    // Log source audio format
                    if let descs = try? await audioTrack.load(.formatDescriptions) {
                        for desc in descs {
                            if let basic = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                                plog("📖 AssetReader source format: sr=\(basic.mSampleRate) ch=\(basic.mChannelsPerFrame) bitsPerCh=\(basic.mBitsPerChannel) formatID=\(basic.mFormatID)")
                            }
                        }
                    }

                    var bufferCount = 0
                    var totalFrames: Int64 = 0
                    // An AAC packet is 1024 frames, so a per-sample-buffer
                    // handoff floods the pump; coalesce to native size first.
                    let accumulator = PCMBufferAccumulator()
                    while reader.status == .reading {
                        guard !Task.isCancelled else {
                            reader.cancelReading()
                            return
                        }

                        guard let sampleBuffer = output.copyNextSampleBuffer() else {
                            break
                        }

                        if let pcmBuffer = self.createPCMBuffer(from: sampleBuffer, format: outputFormat) {
                            bufferCount += 1
                            totalFrames += Int64(pcmBuffer.frameLength)
                            for coalesced in try accumulator.absorb(pcmBuffer) {
                                try await AudioBufferStreamFactory.yieldWithBackpressure(
                                    coalesced,
                                    to: continuation
                                )
                            }
                        }
                    }
                    plog("📖 AssetReader done: status=\(reader.status.rawValue) buffers=\(bufferCount) totalFrames=\(totalFrames)")

                    if reader.status == .failed {
                        let errMsg = reader.error?.localizedDescription ?? "Reader failed"
                        plog("⚠️ AssetReader FAILED: \(errMsg)")
                        continuation.finish(throwing: AudioDecoderError.decodingFailed(errMsg))
                    } else {
                        // Flush the tail only on the success path.
                        for remainder in accumulator.finish() {
                            try await AudioBufferStreamFactory.yieldWithBackpressure(
                                remainder,
                                to: continuation
                            )
                        }
                        continuation.finish()
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    private func createPCMBuffer(from sampleBuffer: CMSampleBuffer, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return nil
        }
        buffer.frameLength = frameCount

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }

        var lengthAtOffset: Int = 0
        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?

        let status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
                                                  totalLengthOut: &totalLength, dataPointerOut: &dataPointer)
        guard status == noErr, let data = dataPointer else { return nil }

        let channelCount = Int(format.channelCount)
        let bytesPerFrame = Int(frameCount) * MemoryLayout<Float>.size

        for ch in 0..<channelCount {
            guard let channelData = buffer.floatChannelData?[ch] else { continue }
            let sourceOffset = ch * bytesPerFrame
            if sourceOffset + bytesPerFrame <= totalLength {
                memcpy(channelData, data.advanced(by: sourceOffset), bytesPerFrame)
            }
        }

        return buffer
    }
}
