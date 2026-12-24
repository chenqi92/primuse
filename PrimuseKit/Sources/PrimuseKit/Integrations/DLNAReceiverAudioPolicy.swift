import Foundation

/// DLNA 接收端专属高频柔化档位（8 kHz 二阶 Butterworth 高架负增益衰减）。
///
/// - `.off`：零处理，高保真直通模式下保持严格 1:1 Bit-Perfect 逐位直出。
/// - `.gentle` / `.warm`：仅在 DLNA 接收播放（`sourceID == "dlna"`）且非 DSD DoP 原码载波时启用；
///   在保持硬件输出采样率原生跟随、不挂载混音器/压缩器/混响/变速器的最短 64-bit 路径上施加轻微高频滚降，
///   缓解高解析音源搭配偏亮 DAC / 耳机时的高频刺激感。纯负增益确保全频段峰值 `<= 0 dB`，无削波风险。
public enum DLNAReceiverTrebleRollOff: String, CaseIterable, Codable, Sendable, Identifiable {
    case off
    case gentle
    case warm

    public static let storageKey = "dlna.trebleRollOff"
    public static let shelfFrequencyHz: Double = 8_000
    public static let butterworthQ: Double = 0.7071067811865476

    public var id: String { rawValue }

    public var gainDB: Double {
        switch self {
        case .off: 0
        case .gentle: -1.5
        case .warm: -3.0
        }
    }

    public var peqFilter: PEQFilter? {
        guard self != .off else { return nil }
        return PEQFilter(
            kind: .highShelf,
            frequency: Self.shelfFrequencyHz,
            gain: gainDB,
            q: Self.butterworthQ,
            enabled: true
        )
    }

    /// 按当前采样率生成实时双精度 Biquad 配置；采样率不足以容纳 8 kHz 搁架频点时安全回退为直通。
    public func renderConfiguration(sampleRate: Double) -> EQRenderConfiguration {
        guard let filter = peqFilter,
              sampleRate.isFinite,
              sampleRate > Self.shelfFrequencyHz * 2.02 else {
            return .flat
        }
        return EQRenderConfiguration(
            filters: [EQBiquad(filter: filter, sampleRate: sampleRate)],
            preampDB: 0
        )
    }
}

/// DLNA 接收端实时音频信号链路快照，仅陈述系统可证实的真实链路节点与硬件状态。
public struct DLNAReceiverSignalPathSnapshot: Sendable, Equatable {
    public enum ProcessingStage: Sendable, Equatable {
        /// 高保真直通：1:1 逐位直通 PCM（无混音器、无音效、无增益衰减）。
        case bitPerfectPCM
        /// 高保真直通：DSD DoP 1-bit 原码封装直出（不可叠加数字滤波）。
        case bitPerfectDoP
        /// 高保真直通采样率匹配管线 + 单级 64-bit 高频柔化搁架滤波（绕过混音器与其余音效）。
        case directTrebleRollOff(DLNAReceiverTrebleRollOff)
        /// 音效处理输出管线。
        case effectsChain(sampleRateMatched: Bool, eqEnabled: Bool, rollOff: DLNAReceiverTrebleRollOff)
    }

    public let transportProtocol: String?
    public let sourceSpecText: String?
    public let isSourceLossless: Bool
    public let sourceSampleRateHz: Int?
    public let processing: ProcessingStage
    public let outputDeviceName: String?
    public let hardwareSampleRateHz: Int?
    public let isSampleRateMatched: Bool

    public init(
        transportProtocol: String?,
        sourceSpecText: String?,
        isSourceLossless: Bool,
        sourceSampleRateHz: Int?,
        processing: ProcessingStage,
        outputDeviceName: String?,
        hardwareSampleRateHz: Int?,
        isSampleRateMatched: Bool
    ) {
        self.transportProtocol = transportProtocol
        self.sourceSpecText = sourceSpecText
        self.isSourceLossless = isSourceLossless
        self.sourceSampleRateHz = sourceSampleRateHz
        self.processing = processing
        self.outputDeviceName = outputDeviceName
        self.hardwareSampleRateHz = hardwareSampleRateHz
        self.isSampleRateMatched = isSampleRateMatched
    }

    public var isBitPerfect: Bool {
        switch processing {
        case .bitPerfectPCM, .bitPerfectDoP: true
        case .directTrebleRollOff, .effectsChain: false
        }
    }

    public static func build(
        transportProtocol: String?,
        sourceFormat: AudioFormat?,
        sourceCodec: AudioFormat?,
        sourceSampleRateHz: Int?,
        sourceBitDepth: Int?,
        isHighFidelityOutputMode: Bool,
        usesDSDCarrier: Bool,
        matchOutputSampleRateEnabled: Bool,
        eqEnabled: Bool,
        trebleRollOff: DLNAReceiverTrebleRollOff,
        outputDeviceName: String?,
        observedHardwareSampleRateHz: Double
    ) -> DLNAReceiverSignalPathSnapshot {
        let effectiveFormat = sourceCodec ?? sourceFormat
        let isLossless = effectiveFormat?.isLossless ?? false
        let specText = sourceFormat.map { fmt in
            DLNARendererTransportPolicy.audioSpecBadgeText(
                format: fmt,
                audioCodec: sourceCodec,
                sampleRate: sourceSampleRateHz,
                bitDepth: sourceBitDepth
            )
        }
        let hwRate: Int? = observedHardwareSampleRateHz.isFinite && observedHardwareSampleRateHz >= 8_000
            ? Int(exactly: observedHardwareSampleRateHz.rounded())
            : nil

        let rateMatched: Bool = {
            guard let srcRate = sourceSampleRateHz, srcRate > 0, let hwRate else { return false }
            if usesDSDCarrier, srcRate >= 2_822_400 {
                // DoP carrier rate is DSD bit-rate / 16 (e.g. DSD64 2.8224 MHz -> 176.4 kHz PCM carrier)
                return abs(hwRate - (srcRate / 16)) <= 2
            }
            return abs(hwRate - srcRate) <= 2
        }()

        let stage: ProcessingStage
        if isHighFidelityOutputMode {
            if usesDSDCarrier {
                stage = .bitPerfectDoP
            } else if trebleRollOff != .off,
                      let rate = (hwRate ?? sourceSampleRateHz),
                      Double(rate) > DLNAReceiverTrebleRollOff.shelfFrequencyHz * 2.02 {
                stage = .directTrebleRollOff(trebleRollOff)
            } else {
                stage = .bitPerfectPCM
            }
        } else {
            stage = .effectsChain(
                sampleRateMatched: matchOutputSampleRateEnabled || rateMatched,
                eqEnabled: eqEnabled,
                rollOff: trebleRollOff
            )
        }

        return DLNAReceiverSignalPathSnapshot(
            transportProtocol: transportProtocol,
            sourceSpecText: specText,
            isSourceLossless: isLossless,
            sourceSampleRateHz: sourceSampleRateHz,
            processing: stage,
            outputDeviceName: outputDeviceName,
            hardwareSampleRateHz: hwRate,
            isSampleRateMatched: rateMatched
        )
    }

    public static func formatSampleRate(_ hz: Int) -> String {
        let khz = Double(hz) / 1_000
        if khz.truncatingRemainder(dividingBy: 1) == 0 {
            return String(format: "%.0f kHz", khz)
        }
        return String(format: "%.1f kHz", khz)
    }
}
