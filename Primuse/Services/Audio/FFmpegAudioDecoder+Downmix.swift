@preconcurrency import AVFoundation
import Foundation
import PrimuseKit

final class FFmpegInputBufferBox: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: AVAudioPCMBuffer?

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func take() -> AVAudioPCMBuffer? {
        lock.lock()
        defer { lock.unlock() }
        defer { buffer = nil }
        return buffer
    }
}

extension FFmpegBlockingLane {
    /// Creates an isolated serial playback lane per `FFmpegBridgeWorker` instance
    /// so an abandoned or slow `avformat_open_input` on Track 1 never head-of-line
    /// blocks Track 2..N startups or concurrent gapless/crossfade preparations.
    static func makePlaybackLane() -> FFmpegBlockingLane {
        FFmpegBlockingLane(
            label: "com.welape.yuanyin.ffmpeg-playback.\(UUID().uuidString)",
            qos: .userInitiated
        )
    }
}

extension FFmpegAudioDecoder {
    /// Creates a playback-grade `AVAudioConverter` enabling `downmix = true`
    /// whenever `sourceFormat.channelCount > outputFormat.channelCount` so
    /// stereo-to-mono and multichannel-to-stereo routes fold channels down
    /// instead of dropping channels `>= outputFormat.channelCount`.
    static func makePlaybackConverter(
        from sourceFormat: AVAudioFormat,
        to outputFormat: AVAudioFormat
    ) throws -> AVAudioConverter {
        guard let newConverter = AVAudioConverter(
            from: sourceFormat,
            to: outputFormat
        ) else {
            throw AudioDecoderError.converterCreationFailed
        }
        newConverter.usePlaybackResampling()
        if AudioChannelConversionPolicy.requiresDownmix(
            sourceChannelCount: Int(sourceFormat.channelCount),
            outputChannelCount: Int(outputFormat.channelCount)
        ) {
            newConverter.downmix = true
        }
        return newConverter
    }

    static func convert(
        _ source: AVAudioPCMBuffer,
        to outputFormat: AVAudioFormat,
        using converter: AVAudioConverter
    ) throws -> AVAudioPCMBuffer {
        let ratio = outputFormat.sampleRate / source.format.sampleRate
        let rawFrames = ceil(Double(source.frameLength) * ratio)
        let clampedFrames = min(max(1.0, rawFrames.isFinite ? rawFrames : 1.0), Double(UInt32.max - 128))
        let capacity = AVAudioFrameCount(clampedFrames) + 64
        guard let output = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: max(1, capacity)
        ) else {
            throw AudioDecoderError.bufferAllocationFailed
        }
        let input = FFmpegInputBufferBox(source)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
            if let buffer = input.take() {
                outStatus.pointee = .haveData
                return buffer
            }
            outStatus.pointee = .noDataNow
            return nil
        }
        if let conversionError { throw conversionError }
        if status == .error {
            throw AudioDecoderError.decodingFailed("FFmpeg PCM conversion failed")
        }
        return output
    }

    static func drain(
        converter: AVAudioConverter,
        outputFormat: AVAudioFormat
    ) throws -> [AVAudioPCMBuffer] {
        var drained: [AVAudioPCMBuffer] = []
        while true {
            guard let output = AVAudioPCMBuffer(
                pcmFormat: outputFormat,
                frameCapacity: 8192
            ) else {
                throw AudioDecoderError.bufferAllocationFailed
            }
            var conversionError: NSError?
            let status = converter.convert(
                to: output,
                error: &conversionError
            ) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if let conversionError { throw conversionError }
            if status == .error {
                throw AudioDecoderError.decodingFailed("FFmpeg PCM converter drain failed")
            }
            if output.frameLength > 0 { drained.append(output) }
            if status == .endOfStream || output.frameLength == 0 { return drained }
        }
    }
}
