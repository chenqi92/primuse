import Accelerate
import Foundation

public struct TrackInspection: Sendable {
    public enum Failure: Error { case unsupported, invalidPCM, incomplete, tooLong }

    public struct Column: Sendable, Equatable {
        public let low, high, rms: Float
        public let suspectedClip: Bool
    }

    public struct Attack: Sendable, Equatable {
        public let time: TimeInterval
        public let envelope: [Float]
        public let sampleSeconds: Double
        public let peakIndex, riseStart, riseEnd: Int
        public let rise: Float
        public var riseMilliseconds: Double { Double(riseEnd - riseStart) * sampleSeconds * 1000 }
    }

    public let duration: TimeInterval
    public let sampleRate: Double
    public let channels: Int
    public let waveform: [Column]
    /// Row-major. Width equals waveform.count. Top to bottom is Nyquist to
    /// DC, with each byte mapping a bin peak from -100 to 0 dBFS.
    public let spectrum: [UInt8]
    public let samplePeakDBFS, truePeakDBTP: Double?
    public let integratedLUFS, loudnessRangeLU: Double?
    public let suspectedClips: Int
    public let attacks: [Attack]

    public var peakToLoudness: Double? {
        guard let truePeakDBTP, let integratedLUFS else { return nil }
        return truePeakDBTP - integratedLUFS
    }
}

/// Single-owner streaming analyzer. Independent of decoder buffer size. Only
/// 100 ms energy values grow with duration (at most 72,000 doubles).
public final class TrackInspectionAnalyzer {
    public static let maximumDuration: TimeInterval = 7200
    private static let block = TrackInspectionPlot.block
    private let plot: TrackInspectionPlot
    private let attacks: TrackInspectionAttacks
    private let meters: [TrackInspectionLevels]
    private let rate: Double
    private var loudness: TrackInspectionLoudness
    private var samples: [[Float]]
    private var powers = [Double](repeating: 0, count: block)
    private var magnitudes = [Float](repeating: 0, count: block)
    private var pending = 0
    private var frames = 0
    private var peak: Float = 0
    private var finished = false

    public init(sampleRate: Double, channels: Int) throws {
        guard sampleRate.isFinite, (8000...384000).contains(sampleRate), (1...2).contains(channels),
              let plot = TrackInspectionPlot() else { throw TrackInspection.Failure.unsupported }
        rate = sampleRate
        self.plot = plot
        meters = try (0..<channels).map { _ in
            guard let meter = TrackInspectionLevels(rate: sampleRate, capacity: Self.block) else {
                throw TrackInspection.Failure.unsupported
            }
            return meter
        }
        attacks = .init(rate: sampleRate)
        loudness = .init(rate: sampleRate)
        samples = Array(repeating: Array(repeating: 0, count: Self.block), count: channels)
    }

    public func append(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>? = nil) throws {
        guard !finished, meters.count == (right == nil ? 1 : 2), (right?.count ?? left.count) == left.count else {
            throw TrackInspection.Failure.invalidPCM
        }
        guard left.count <= Int(rate * Self.maximumDuration) - frames else { throw TrackInspection.Failure.tooLong }
        var offset = 0
        while offset < left.count {
            let length = min(Self.block - pending, left.count - offset)
            let source = offset..<(offset + length)
            let target = pending..<(pending + length)
            samples[0].replaceSubrange(target, with: left[source])
            if let right { samples[1].replaceSubrange(target, with: right[source]) }
            frames += length
            pending += length
            offset += length
            if pending == Self.block { try processBlock() }
        }
    }

    public func finish() throws -> TrackInspection {
        guard !finished, frames > 0 else { throw TrackInspection.Failure.incomplete }
        finished = true
        if pending > 0 { try processBlock() }
        for meter in meters { meter.flush() }
        let duration = Double(frames) / rate
        let overview = plot.finish()
        let truePeak = meters.map(\.truePeak).max() ?? peak
        return TrackInspection(
            duration: duration, sampleRate: rate, channels: meters.count,
            waveform: overview.waveform, spectrum: overview.spectrum,
            samplePeakDBFS: peak > 0 ? 20 * log10(Double(peak)) : nil,
            truePeakDBTP: truePeak > 0 ? 20 * log10(Double(truePeak)) : nil,
            integratedLUFS: loudness.integratedLUFS(peak: peak, duration: duration),
            loudnessRangeLU: loudness.rangeLU(),
            suspectedClips: meters.reduce(0) { $0 + $1.suspectedClips },
            attacks: attacks.finish()
        )
    }

    private func processBlock() throws {
        let n = vDSP_Length(pending)
        vDSP_vclrD(&powers, 1, n)
        var clipped = false
        for (index, meter) in meters.enumerated() {
            let local = try plot.addChannel(samples[index], count: pending)
            let before = meter.suspectedClips
            meter.measure(samples[index], count: pending, peak: local, energy: &powers)
            if meter.suspectedClips > before { clipped = true }
            peak = max(peak, local)
        }
        plot.endBlock(clipped: clipped)
        try loudness.append(powers, count: pending)
        if meters.count == 2 {
            vDSP_vmaxmg(samples[0], 1, samples[1], 1, &magnitudes, 1, n)
            attacks.append(magnitudes, count: pending)
        } else {
            attacks.append(samples[0], count: pending)
        }
        pending = 0
    }
}
