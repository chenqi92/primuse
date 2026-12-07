import Foundation
import Testing
@testable import PrimuseKit

@Suite("DLNA 接收端高频柔化滤波与信号链路快照")
struct DLNAReceiverAudioPolicyTests {
    @Test("高频柔化在 48/96/192 kHz 生成零正增益高架滤波，低采样率与关闭态安全直通")
    func highShelfFilterFrequencyResponseAndZeroClipping() {
        #expect(DLNAReceiverTrebleRollOff.off.peqFilter == nil)
        #expect(DLNAReceiverTrebleRollOff.off.renderConfiguration(sampleRate: 96_000) == .flat)
        #expect(DLNAReceiverTrebleRollOff.gentle.renderConfiguration(sampleRate: 16_000) == .flat)

        for rate in [48_000.0, 96_000.0, 192_000.0] {
            let gentle = DLNAReceiverTrebleRollOff.gentle.renderConfiguration(sampleRate: rate)
            #expect(gentle.filters.count == 1)
            #expect(gentle.preampDB == 0)
            let gentlePeak = EQRenderConfiguration.peakGainDB(filters: gentle.filters, sampleRate: rate)
            #expect(gentlePeak <= 0.01)

            let biquad = gentle.filters[0]
            #expect(abs(biquad.gainDB(frequency: 100, sampleRate: rate)) < 0.05)
            #expect(biquad.gainDB(frequency: 18_000, sampleRate: rate) < -1.1)

            let warm = DLNAReceiverTrebleRollOff.warm.renderConfiguration(sampleRate: rate)
            #expect(warm.filters.count == 1)
            let warmBiquad = warm.filters[0]
            #expect(warmBiquad.gainDB(frequency: 18_000, sampleRate: rate) < -2.2)
            #expect(EQRenderConfiguration.peakGainDB(filters: warm.filters, sampleRate: rate) <= 0.01)
        }
    }

    @Test("信号链路快照如实区分逐位直通、DoP 原码载波、直通高频柔化与音效采样率匹配")
    func signalPathSnapshotAccuratelyClassifiesStages() {
        let bitPerfect = DLNAReceiverSignalPathSnapshot.build(
            transportProtocol: "UPnP",
            sourceFormat: .flac,
            sourceCodec: .flac,
            sourceSampleRateHz: 96_000,
            sourceBitDepth: 24,
            isHighFidelityOutputMode: true,
            usesDSDCarrier: false,
            matchOutputSampleRateEnabled: true,
            eqEnabled: false,
            trebleRollOff: .off,
            outputDeviceName: "USB Audio DAC",
            observedHardwareSampleRateHz: 96_000
        )
        #expect(bitPerfect.isBitPerfect)
        #expect(bitPerfect.isSourceLossless)
        #expect(bitPerfect.isSampleRateMatched)
        #expect(bitPerfect.processing == .bitPerfectPCM)
        #expect(bitPerfect.sourceSpecText == "FLAC · 24-bit / 96 kHz")

        let directGentle = DLNAReceiverSignalPathSnapshot.build(
            transportProtocol: "UPnP",
            sourceFormat: .flac,
            sourceCodec: .flac,
            sourceSampleRateHz: 48_000,
            sourceBitDepth: 24,
            isHighFidelityOutputMode: true,
            usesDSDCarrier: false,
            matchOutputSampleRateEnabled: true,
            eqEnabled: false,
            trebleRollOff: .gentle,
            outputDeviceName: "USB Audio DAC",
            observedHardwareSampleRateHz: 48_000
        )
        #expect(!directGentle.isBitPerfect)
        #expect(directGentle.isSampleRateMatched)
        #expect(directGentle.processing == .directTrebleRollOff(.gentle))

        // DSD64 (2.8224 MHz) over 176.4 kHz DoP carrier must never claim digital roll-off
        let dop = DLNAReceiverSignalPathSnapshot.build(
            transportProtocol: "OpenHome",
            sourceFormat: .dsf,
            sourceCodec: nil,
            sourceSampleRateHz: 2_822_400,
            sourceBitDepth: 1,
            isHighFidelityOutputMode: true,
            usesDSDCarrier: true,
            matchOutputSampleRateEnabled: true,
            eqEnabled: false,
            trebleRollOff: .warm,
            outputDeviceName: "USB Audio DAC",
            observedHardwareSampleRateHz: 176_400
        )
        #expect(dop.isBitPerfect)
        #expect(dop.isSampleRateMatched)
        #expect(dop.processing == .bitPerfectDoP)

        let effects = DLNAReceiverSignalPathSnapshot.build(
            transportProtocol: "UPnP",
            sourceFormat: .mp3,
            sourceCodec: .mp3,
            sourceSampleRateHz: 44_100,
            sourceBitDepth: nil,
            isHighFidelityOutputMode: false,
            usesDSDCarrier: false,
            matchOutputSampleRateEnabled: true,
            eqEnabled: true,
            trebleRollOff: .warm,
            outputDeviceName: nil,
            observedHardwareSampleRateHz: 44_100
        )
        #expect(!effects.isBitPerfect)
        #expect(!effects.isSourceLossless)
        #expect(effects.processing == .effectsChain(sampleRateMatched: true, eqEnabled: true, rollOff: .warm))
        #expect(DLNAReceiverSignalPathSnapshot.formatSampleRate(44_100) == "44.1 kHz")
        #expect(DLNAReceiverSignalPathSnapshot.formatSampleRate(96_000) == "96 kHz")
    }
}
