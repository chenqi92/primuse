import AVFoundation
import CoreMedia
import Foundation

/// 从本地可读音频资产（`file://` 或 `ipod-library://`）按需分片读取单声道 Float32 PCM 并写入 `SpectrumSampleRing`，
/// 自动跟随播放时间推进、暂停以及前向/后向拖拽跳转（seek），不接入任何音频输出硬件。
public struct AssetPCMSourceCursor {
    public let asset: AVURLAsset
    public let track: AVAssetTrack
    public let sampleRate: Double

    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var pendingSamples: [Float] = []
    private var pendingOffset = 0
    private var decodedSampleCursor: Int64 = 0
    private var segmentStartSample: Int64 = 0
    private var anchoredPTS = false

    public init(asset: AVURLAsset, track: AVAssetTrack, sampleRate: Double) {
        self.asset = asset
        self.track = track
        self.sampleRate = sampleRate
    }

    public mutating func cancel() {
        reader?.cancelReading()
        reader = nil
        output = nil
        pendingSamples.removeAll(keepingCapacity: false)
        pendingOffset = 0
    }

    @discardableResult
    public mutating func reopen(around playbackSeconds: TimeInterval, ring: SpectrumSampleRing) -> Bool {
        cancel()
        ring.reset()
        let startSeconds = max(0, playbackSeconds - 0.04)
        guard let newReader = try? AVAssetReader(asset: asset) else { return false }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
        ]
        let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        trackOutput.alwaysCopiesSampleData = false
        guard newReader.canAdd(trackOutput) else { return false }
        newReader.add(trackOutput)
        newReader.timeRange = CMTimeRange(
            start: CMTime(seconds: startSeconds, preferredTimescale: 48_000),
            duration: .positiveInfinity
        )
        guard newReader.startReading() else { return false }
        reader = newReader
        output = trackOutput
        let initialSample = Int64((startSeconds * sampleRate).rounded())
        decodedSampleCursor = initialSample
        segmentStartSample = initialSample
        anchoredPTS = false
        return true
    }

    /// 推进解码游标以覆盖 `targetSample`（保持最多约 220ms 预读），返回 `targetSample` 在 `ring` 中对应的 `windowEnd`。
    public mutating func advance(to targetSample: Int64, ring: SpectrumSampleRing) -> Int64? {
        let maxBackwardSamples = Int64(min(Double(ring.capacity) * 0.7, sampleRate * 1.5))
        let maxForwardJumpSamples = Int64(sampleRate * 1.2)
        let earliestAvailableSample = max(segmentStartSample, decodedSampleCursor - maxBackwardSamples)

        if reader == nil
            || targetSample < earliestAvailableSample
            || targetSample > decodedSampleCursor + maxForwardJumpSamples {
            guard reopen(around: Double(targetSample) / sampleRate, ring: ring) else { return nil }
        }

        let readAheadLimit = targetSample + Int64(sampleRate * 0.22)
        let sliceSize = 4_096

        while decodedSampleCursor < readAheadLimit {
            if pendingOffset < pendingSamples.count {
                let available = pendingSamples.count - pendingOffset
                let count = min(available, sliceSize)
                pendingSamples.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        _ = ring.write(base + pendingOffset, frameCount: count, stride: 1)
                    }
                }
                pendingOffset += count
                decodedSampleCursor += Int64(count)
                if pendingOffset >= pendingSamples.count {
                    pendingSamples.removeAll(keepingCapacity: true)
                    pendingOffset = 0
                }
                continue
            }

            guard let activeReader = reader,
                  activeReader.status == .reading,
                  let trackOutput = output,
                  let sampleBuffer = trackOutput.copyNextSampleBuffer() else {
                break
            }

            if !anchoredPTS {
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                if pts.isNumeric {
                    let ptsSeconds = max(0, CMTimeGetSeconds(pts))
                    if ptsSeconds.isFinite {
                        let anchored = Int64((ptsSeconds * sampleRate).rounded())
                        decodedSampleCursor = anchored
                        segmentStartSample = anchored
                    }
                }
                anchoredPTS = true
            }

            let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
            guard frameCount > 0, let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let byteCount = frameCount * MemoryLayout<Float>.size
            let totalLength = CMBlockBufferGetDataLength(blockBuffer)
            let actualFrames = min(frameCount, totalLength / MemoryLayout<Float>.size)
            guard actualFrames > 0 else { continue }

            var lengthAtOffset = 0
            var totalLen = 0
            var dataPointer: UnsafeMutablePointer<CChar>?
            let status = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: &totalLen,
                dataPointerOut: &dataPointer
            )
            if status == kCMBlockBufferNoErr, let dataPointer, lengthAtOffset >= actualFrames * MemoryLayout<Float>.size {
                dataPointer.withMemoryRebound(to: Float.self, capacity: actualFrames) { floatPtr in
                    if actualFrames <= sliceSize {
                        _ = ring.write(floatPtr, frameCount: actualFrames, stride: 1)
                        decodedSampleCursor += Int64(actualFrames)
                    } else {
                        pendingSamples.removeAll(keepingCapacity: true)
                        pendingSamples.append(contentsOf: UnsafeBufferPointer(start: floatPtr, count: actualFrames))
                        pendingOffset = 0
                    }
                }
            } else {
                var scratch = [Float](repeating: 0, count: actualFrames)
                let copiedStatus = scratch.withUnsafeMutableBytes { rawBuf -> OSStatus in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: min(byteCount, rawBuf.count), destination: base)
                }
                if copiedStatus == kCMBlockBufferNoErr {
                    pendingSamples = scratch
                    pendingOffset = 0
                }
            }
        }

        let written = ring.state().written
        guard written > 0 else { return nil }
        let behind = max(0, min(decodedSampleCursor - targetSample, written - 1))
        return written - behind
    }
}
