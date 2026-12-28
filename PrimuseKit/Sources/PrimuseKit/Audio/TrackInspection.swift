import Accelerate
import Foundation

public struct TrackInspection: Sendable {
    public enum Failure: Error { case unsupported, invalidPCM, incomplete, tooLong }
    public enum Mode: Sendable, Equatable {
        /// Fast sampled spectrogram & waveform overview without 4x oversampled true-peak / LUFS decoding.
        case fastOverview
        /// Full sequential decode with oversampled true peak, EBU R128 loudness, and attack transients.
        case fullPrecision
    }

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
    public let isFastOverview: Bool

    public init(
        duration: TimeInterval,
        sampleRate: Double,
        channels: Int,
        waveform: [Column],
        spectrum: [UInt8],
        samplePeakDBFS: Double?,
        truePeakDBTP: Double?,
        integratedLUFS: Double?,
        loudnessRangeLU: Double?,
        suspectedClips: Int,
        attacks: [Attack],
        isFastOverview: Bool = false
    ) {
        self.duration = duration
        self.sampleRate = sampleRate
        self.channels = channels
        self.waveform = waveform
        self.spectrum = spectrum
        self.samplePeakDBFS = samplePeakDBFS
        self.truePeakDBTP = truePeakDBTP
        self.integratedLUFS = integratedLUFS
        self.loudnessRangeLU = loudnessRangeLU
        self.suspectedClips = suspectedClips
        self.attacks = attacks
        self.isFastOverview = isFastOverview
    }

    public var peakToLoudness: Double? {
        guard let truePeakDBTP, let integratedLUFS else { return nil }
        return truePeakDBTP - integratedLUFS
    }

    /// Frequency axis legend ticks in kHz, ordered from Nyquist (top) down to 0 kHz (bottom).
    public static func frequencyTickKHz(sampleRate: Double, expanded: Bool) -> [Double] {
        let nyquist = max(1.0, sampleRate / 2000.0)
        guard expanded else {
            return [nyquist, nyquist * 0.75, nyquist * 0.5, nyquist * 0.25, 0]
        }
        if nyquist <= 25.0 {
            let presets: [Double] = [20, 18, 16, 14, 12, 10, 8, 6, 4, 2, 0]
            return [nyquist] + presets.filter { $0 < nyquist - 1.1 }
        }
        if nyquist <= 50.0 {
            var ticks: [Double] = [nyquist]
            var freq = floor(nyquist / 4.0) * 4.0
            while freq >= 0 {
                if freq < nyquist - 2.0 { ticks.append(freq) }
                freq -= 4.0
            }
            if ticks.last != 0 { ticks.append(0) }
            return ticks
        }
        var ticks: [Double] = [nyquist]
        var freq = floor(nyquist / 10.0) * 10.0
        while freq >= 0 {
            if freq < nyquist - 4.0 { ticks.append(freq) }
            freq -= 10.0
        }
        if ticks.last != 0 { ticks.append(0) }
        return ticks
    }
}

/// Single-owner streaming analyzer. Independent of decoder buffer size. Only
/// 100 ms energy values grow with duration (at most 72,000 doubles).
public final class TrackInspectionAnalyzer {
    public static let maximumDuration: TimeInterval = 7200
    private static let block = TrackInspectionPlot.block
    private let mode: TrackInspection.Mode
    private let totalDurationHint: TimeInterval?
    private let channelCount: Int
    private let plot: TrackInspectionPlot
    private let attacks: TrackInspectionAttacks?
    private let meters: [TrackInspectionLevels]
    private let rate: Double
    private var loudness: TrackInspectionLoudness?
    private var samples: [[Float]]
    private var powers = [Double](repeating: 0, count: block)
    private var magnitudes = [Float](repeating: 0, count: block)
    private var pending = 0
    private var frames = 0
    private var peak: Float = 0
    private var fastSuspectedClips = 0
    private var finished = false

    public init(
        sampleRate: Double,
        channels: Int,
        mode: TrackInspection.Mode = .fullPrecision,
        totalDurationHint: TimeInterval? = nil
    ) throws {
        guard sampleRate.isFinite, (8000...384000).contains(sampleRate), (1...2).contains(channels),
              let plot = TrackInspectionPlot() else { throw TrackInspection.Failure.unsupported }
        self.mode = mode
        self.totalDurationHint = totalDurationHint
        self.channelCount = channels
        rate = sampleRate
        self.plot = plot
        if mode == .fullPrecision {
            meters = try (0..<channels).map { _ in
                guard let meter = TrackInspectionLevels(rate: sampleRate, capacity: Self.block) else {
                    throw TrackInspection.Failure.unsupported
                }
                return meter
            }
            attacks = .init(rate: sampleRate)
            loudness = .init(rate: sampleRate)
        } else {
            meters = []
            attacks = nil
            loudness = nil
        }
        samples = Array(repeating: Array(repeating: 0, count: Self.block), count: channels)
    }

    public func append(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>? = nil) throws {
        guard !finished, channelCount == (right == nil ? 1 : 2), (right?.count ?? left.count) == left.count else {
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
        let overview = plot.finish()
        if mode == .fastOverview {
            let resolvedDuration: TimeInterval
            if let hint = totalDurationHint, hint.isFinite, hint > 0 {
                resolvedDuration = hint
            } else {
                resolvedDuration = Double(frames) / rate
            }
            return TrackInspection(
                duration: resolvedDuration,
                sampleRate: rate,
                channels: channelCount,
                waveform: overview.waveform,
                spectrum: overview.spectrum,
                samplePeakDBFS: peak > 0 ? 20 * log10(Double(peak)) : nil,
                truePeakDBTP: nil,
                integratedLUFS: nil,
                loudnessRangeLU: nil,
                suspectedClips: fastSuspectedClips,
                attacks: [],
                isFastOverview: true
            )
        }
        for meter in meters { meter.flush() }
        let duration = Double(frames) / rate
        let truePeak = meters.map(\.truePeak).max() ?? peak
        return TrackInspection(
            duration: duration, sampleRate: rate, channels: channelCount,
            waveform: overview.waveform, spectrum: overview.spectrum,
            samplePeakDBFS: peak > 0 ? 20 * log10(Double(peak)) : nil,
            truePeakDBTP: truePeak > 0 ? 20 * log10(Double(truePeak)) : nil,
            integratedLUFS: loudness?.integratedLUFS(peak: peak, duration: duration),
            loudnessRangeLU: loudness?.rangeLU(),
            suspectedClips: meters.reduce(0) { $0 + $1.suspectedClips },
            attacks: attacks?.finish() ?? [],
            isFastOverview: false
        )
    }

    private func processBlock() throws {
        if mode == .fastOverview {
            var clipped = false
            for index in 0..<channelCount {
                let local = try plot.addChannel(samples[index], count: pending)
                peak = max(peak, local)
                if local >= 0.9999 {
                    clipped = true
                    fastSuspectedClips += 1
                }
            }
            plot.endBlock(clipped: clipped)
            pending = 0
            return
        }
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
        try loudness?.append(powers, count: pending)
        if channelCount == 2 {
            vDSP_vmaxmg(samples[0], 1, samples[1], 1, &magnitudes, 1, n)
            attacks?.append(magnitudes, count: pending)
        } else {
            attacks?.append(samples[0], count: pending)
        }
        pending = 0
    }
}
