import AVFoundation
import Foundation
import PrimuseKit

/// Fallback decoder using AVAssetReader — handles more MP3 variants and formats
/// that AVAudioFile rejects (VBR, non-standard headers, etc.)
final class AssetReaderDecoder: Sendable {
    private let bufferFrameCount: AVAudioFrameCount = 8192

    func canDecode(url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        // Remote URLs: let AVFoundation handle format detection unless custom
        // headers, approved cleartext plain-socket transport, or a user-pinned
        // self-signed TLS certificate in SSLTrustStore requires our media stack.
        if scheme == "http" || scheme == "https" {
            guard SourceCustomHeaderStore.shared.headers(for: url).isEmpty else {
                return false
            }
            if TrustedHTTPTransport.requiresPlainSocket(for: url) {
                return false
            }
            if scheme == "https", let endpoint = NetworkEndpointIdentity(url: url) {
                if SSLTrustStore.isTrustedSync(domain: endpoint.key)
                    || SSLTrustStore.pinnedCertificateSync(domain: endpoint.key) != nil {
                    return false
                }
            }
            return true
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

                    guard let readerFormat = AVAudioFormat.standardFloatPCM(
                        sampleRate: outputFormat.sampleRate,
                        channels: outputFormat.channelCount
                    ) else {
                        continuation.finish(throwing: AudioDecoderError.converterCreationFailed)
                        return
                    }

                    let outputSettings: [String: Any] = [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: readerFormat.sampleRate,
                        AVNumberOfChannelsKey: readerFormat.channelCount,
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

                    var converter: AVAudioConverter?
                    if readerFormat != outputFormat {
                        guard let created = AVAudioConverter(from: readerFormat, to: outputFormat) else {
                            reader.cancelReading()
                            continuation.finish(throwing: AudioDecoderError.converterCreationFailed)
                            return
                        }
                        created.usePlaybackResampling()
                        converter = created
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

                        if let rawBuffer = Self.copyPCMBuffer(from: sampleBuffer, readerFormat: readerFormat) {
                            let pcmBuffer: AVAudioPCMBuffer
                            if let converter {
                                pcmBuffer = try Self.convertReaderBuffer(
                                    rawBuffer,
                                    to: outputFormat,
                                    using: converter
                                )
                            } else {
                                pcmBuffer = rawBuffer
                            }
                            if pcmBuffer.frameLength > 0 {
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

    static func copyPCMBuffer(
        from sampleBuffer: CMSampleBuffer,
        readerFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numSamples > 0,
              numSamples <= Int(UInt32.max),
              readerFormat.commonFormat == .pcmFormatFloat32,
              !readerFormat.isInterleaved else {
            return nil
        }
        let frameCount = AVAudioFrameCount(numSamples)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: readerFormat, frameCapacity: frameCount),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer),
              let floatChannels = buffer.floatChannelData else {
            return nil
        }

        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        let channelCount = Int(readerFormat.channelCount)
        let bytesPerChannel = numSamples * MemoryLayout<Float>.size
        guard channelCount > 0,
              bytesPerChannel > 0,
              channelCount * bytesPerChannel <= totalLength else {
            return nil
        }

        for ch in 0..<channelCount {
            let sourceOffset = ch * bytesPerChannel
            guard sourceOffset + bytesPerChannel <= totalLength else {
                return nil
            }
            let status = CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: sourceOffset,
                dataLength: bytesPerChannel,
                destination: floatChannels[ch]
            )
            guard status == kCMBlockBufferNoErr else {
                return nil
            }
        }

        buffer.frameLength = frameCount
        return buffer
    }

    private static func convertReaderBuffer(
        _ source: AVAudioPCMBuffer,
        to outputFormat: AVAudioFormat,
        using converter: AVAudioConverter
    ) throws -> AVAudioPCMBuffer {
        guard let output = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: max(1, source.frameLength)
        ) else {
            throw AudioDecoderError.bufferAllocationFailed
        }
        let inputBox = FFmpegInputBufferBox(source)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
            if let next = inputBox.take() {
                outStatus.pointee = .haveData
                return next
            }
            outStatus.pointee = .noDataNow
            return nil
        }
        if let conversionError { throw conversionError }
        if status == .error {
            throw AudioDecoderError.decodingFailed("AssetReader PCM conversion failed")
        }
        return output
    }
}
