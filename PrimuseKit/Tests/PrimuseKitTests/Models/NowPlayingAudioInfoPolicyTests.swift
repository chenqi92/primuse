import Foundation
import Testing
@testable import PrimuseKit

@Suite("Now playing audio info")
struct NowPlayingAudioInfoPolicyTests {
    @Test("Each mode decides which songs get the line")
    func modes() {
        #expect(!NowPlayingAudioInfoMode.off.showsSummary(for: .hiRes))
        #expect(NowPlayingAudioInfoMode.nonStandardOnly.showsSummary(for: .lossless))
        #expect(NowPlayingAudioInfoMode.nonStandardOnly.showsSummary(for: .dsd))
        #expect(!NowPlayingAudioInfoMode.nonStandardOnly.showsSummary(for: .standard))
        #expect(NowPlayingAudioInfoMode.always.showsSummary(for: .standard))
        #expect(NowPlayingAudioInfoMode.resolved(rawValue: nil, fallback: .nonStandardOnly) == .nonStandardOnly)
        #expect(NowPlayingAudioInfoMode.resolved(rawValue: "bogus", fallback: .always) == .always)
        #expect(NowPlayingAudioInfoMode.resolved(rawValue: "off", fallback: .always) == .off)
    }

    @Test("The spec line reads format, resolution and bit rate")
    func specParts() {
        #expect(NowPlayingAudioInfoTextPolicy.specParts(
            formatName: "FLAC", sampleRate: 96_000, bitDepth: 24, bitRate: 2_304, isDSD: false
        ) == ["FLAC", "24bit/96kHz", "2304kbps"])
        #expect(NowPlayingAudioInfoTextPolicy.specParts(
            formatName: "MP3", sampleRate: 44_100, bitDepth: nil, bitRate: 320, isDSD: false
        ) == ["MP3", "44.1kHz", "320kbps"])
        #expect(NowPlayingAudioInfoTextPolicy.specParts(
            formatName: "ALAC", sampleRate: nil, bitDepth: 0, bitRate: nil, isDSD: false
        ) == ["ALAC"])
        #expect(NowPlayingAudioInfoTextPolicy.specParts(
            formatName: "DSF", sampleRate: 2_822_400, bitDepth: 1, bitRate: 5_645, isDSD: true
        ) == ["DSF", "DSD64", "5645kbps"])
        #expect(NowPlayingAudioInfoTextPolicy.specParts(
            formatName: "DFF", sampleRate: 11_289_600, bitDepth: 1, bitRate: nil, isDSD: true
        ) == ["DFF", "DSD256"])
        #expect(NowPlayingAudioInfoTextPolicy.specParts(
            formatName: " ", sampleRate: nil, bitDepth: nil, bitRate: nil, isDSD: false
        ).isEmpty)
    }

    @Test("The quality tag carries a short form of the spec")
    func tagDetail() {
        #expect(NowPlayingAudioInfoTextPolicy.tagDetail(
            formatName: "FLAC", sampleRate: 96_000, bitDepth: 24, bitRate: 2_304, isDSD: false, isLossless: true
        ) == "24/96")
        #expect(NowPlayingAudioInfoTextPolicy.tagDetail(
            formatName: "ALAC", sampleRate: 44_100, bitDepth: 16, bitRate: nil, isDSD: false, isLossless: true
        ) == "16/44.1")
        #expect(NowPlayingAudioInfoTextPolicy.tagDetail(
            formatName: "WAV", sampleRate: 48_000, bitDepth: 0, bitRate: nil, isDSD: false, isLossless: true
        ) == "48kHz")
        #expect(NowPlayingAudioInfoTextPolicy.tagDetail(
            formatName: "FLAC", sampleRate: nil, bitDepth: 24, bitRate: nil, isDSD: false, isLossless: true
        ) == nil)
        #expect(NowPlayingAudioInfoTextPolicy.tagDetail(
            formatName: "DSF", sampleRate: 5_644_800, bitDepth: 1, bitRate: nil, isDSD: true, isLossless: true
        ) == "DSD128")
        #expect(NowPlayingAudioInfoTextPolicy.tagDetail(
            formatName: "DFF", sampleRate: nil, bitDepth: 1, bitRate: nil, isDSD: true, isLossless: true
        ) == nil)
        #expect(NowPlayingAudioInfoTextPolicy.tagDetail(
            formatName: "AAC", sampleRate: 44_100, bitDepth: nil, bitRate: 256, isDSD: false, isLossless: false
        ) == "AAC 256k")
        #expect(NowPlayingAudioInfoTextPolicy.tagDetail(
            formatName: "MP3", sampleRate: 44_100, bitDepth: nil, bitRate: 0, isDSD: false, isLossless: false
        ) == "MP3")
        #expect(NowPlayingAudioInfoTextPolicy.tagDetail(
            formatName: "—", sampleRate: nil, bitDepth: nil, bitRate: nil, isDSD: false, isLossless: false
        ) == nil)
    }

    @Test("The output line says whether the device resamples or locks the rate")
    func output() {
        let resampled = NowPlayingAudioInfoTextPolicy.output(sourceSampleRate: 96_000, outputSampleRate: 48_000)
        #expect(resampled == .init(rateText: "48kHz", match: .resampled))
        let systemManaged = NowPlayingAudioInfoTextPolicy.output(
            sourceSampleRate: 44_100, outputSampleRate: 48_000, outputRateIsSystemManaged: true
        )
        #expect(systemManaged == .init(rateText: "48kHz", match: .systemManaged))
        let systemManagedMatched = NowPlayingAudioInfoTextPolicy.output(
            sourceSampleRate: 48_000, outputSampleRate: 48_000, outputRateIsSystemManaged: true
        )
        #expect(systemManagedMatched == .init(rateText: "48kHz", match: .matched))
        let matched = NowPlayingAudioInfoTextPolicy.output(sourceSampleRate: 44_100, outputSampleRate: 44_100.3)
        #expect(matched == .init(rateText: "44.1kHz", match: .matched))
        let unknown = NowPlayingAudioInfoTextPolicy.output(sourceSampleRate: nil, outputSampleRate: 48_000)
        #expect(unknown == .init(rateText: "48kHz", match: .sourceUnknown))
        #expect(NowPlayingAudioInfoTextPolicy.output(sourceSampleRate: 44_100, outputSampleRate: 0) == nil)
        #expect(NowPlayingAudioInfoTextPolicy.output(sourceSampleRate: 44_100, outputSampleRate: nil) == nil)
    }

    @Test("Mac now-playing spec parts reflect transcoded streams instead of the original FLAC")
    func macSpecParts() {
        let original = NowPlayingAudioInfoTextPolicy.macSpecParts(
            formatName: "FLAC",
            formattedBitRate: "1557 kbps",
            sourceSampleRate: 44_100,
            formattedBitDepth: "16-bit",
            outputSampleRate: 48_000,
            transcodePlan: .original
        )
        #expect(original == ["FLAC", "1557 kbps", "44.1 → 48 kHz", "16-bit"])

        let transcodedAAC = NowPlayingAudioInfoTextPolicy.macSpecParts(
            formatName: "FLAC",
            formattedBitRate: "1557 kbps",
            sourceSampleRate: 44_100,
            formattedBitDepth: "16-bit",
            outputSampleRate: 48_000,
            transcodePlan: .transcode(bitRateKbps: 320, format: .aac)
        )
        #expect(transcodedAAC == ["AAC", "320 kbps", "44.1 → 48 kHz"])

        let transcodedOpus = NowPlayingAudioInfoTextPolicy.macSpecParts(
            formatName: "FLAC",
            formattedBitRate: "2304 kbps",
            sourceSampleRate: 96_000,
            formattedBitDepth: "24-bit",
            outputSampleRate: 48_000,
            transcodePlan: .transcode(bitRateKbps: 192, format: .opus)
        )
        #expect(transcodedOpus == ["Opus", "192 kbps", "48 kHz"])

        let transcodedHiResMP3 = NowPlayingAudioInfoTextPolicy.macSpecParts(
            formatName: "FLAC",
            formattedBitRate: "2304 kbps",
            sourceSampleRate: 96_000,
            formattedBitDepth: "24-bit",
            outputSampleRate: 48_000,
            transcodePlan: .transcode(bitRateKbps: 320, format: .mp3)
        )
        #expect(transcodedHiResMP3 == ["MP3", "320 kbps", "48 kHz"])
    }

    @Test("A server-transcoded stream is described as what arrives, not as the source file")
    func transcodedStream() {
        #expect(NowPlayingAudioInfoTextPolicy.transcodedStream(plan: .original, sourceSampleRate: 44_100) == nil)
        #expect(NowPlayingAudioInfoTextPolicy.transcodedStream(plan: .transcode(bitRateKbps: 0), sourceSampleRate: 44_100) == nil)
        let cd = NowPlayingAudioInfoTextPolicy.transcodedStream(plan: .transcode(bitRateKbps: 192), sourceSampleRate: 44_100)
        #expect(cd == .init(formatName: "MP3", bitRateKbps: 192, sampleRate: 44_100))
        #expect(cd?.tagDetail == "MP3 192k")
        #expect(cd?.specParts == ["MP3", "44.1kHz", "192kbps"])
        // MP3 cannot carry 96 kHz; the server picks a lower rate we cannot see, so none is claimed.
        let hiRes = NowPlayingAudioInfoTextPolicy.transcodedStream(plan: .transcode(bitRateKbps: 320), sourceSampleRate: 96_000)
        #expect(hiRes == .init(formatName: "MP3", bitRateKbps: 320, sampleRate: nil))
        #expect(hiRes?.specParts == ["MP3", "320kbps"])
        #expect(NowPlayingAudioInfoTextPolicy.output(sourceSampleRate: hiRes?.sampleRate, outputSampleRate: 48_000)
                == .init(rateText: "48kHz", match: .sourceUnknown))
    }

    @Test("Badge policy resolves style, unrestricted symbols, and equalizer modes without duplicate or empty tags")
    func badgePolicyModes() {
        // 默认规格模式 + 开启图标 + 独立均衡器标签
        let specsWithEQ = NowPlayingAudioTagBadgePolicy.resolve(
            showsAudio: true,
            showsSymbol: true,
            detailMode: .specs,
            showsEqualizerBadge: true,
            quality: .hiRes,
            isTranscoded: false,
            qualityLabel: "Hi-Res",
            specDetail: "24/48",
            dolbyAtmosLabel: nil,
            activeEqualizerName: "沉浸低音"
        )
        #expect(specsWithEQ.audioSymbol == "waveform.badge.plus")
        #expect(specsWithEQ.audioTitle == "Hi-Res")
        #expect(specsWithEQ.audioDetail == "24/48")
        #expect(specsWithEQ.separateEqualizerName == "沉浸低音")

        // 均衡器合入副段：如 Hi-Res | 沉浸低音，不再重复生成独立均衡器标签
        let embeddedEQ = NowPlayingAudioTagBadgePolicy.resolve(
            showsAudio: true,
            showsSymbol: true,
            detailMode: .equalizer,
            showsEqualizerBadge: true,
            quality: .hiRes,
            isTranscoded: false,
            qualityLabel: "Hi-Res",
            specDetail: "24/48",
            dolbyAtmosLabel: nil,
            activeEqualizerName: "沉浸低音"
        )
        #expect(embeddedEQ.audioTitle == "Hi-Res")
        #expect(embeddedEQ.audioDetail == "沉浸低音")
        #expect(embeddedEQ.separateEqualizerName == nil)

        // 均衡器关闭或被旁路时，不留空竖线，仍保留音质等级
        let eqOff = NowPlayingAudioTagBadgePolicy.resolve(
            showsAudio: true,
            showsSymbol: false,
            detailMode: .equalizer,
            showsEqualizerBadge: true,
            quality: .lossless,
            isTranscoded: false,
            qualityLabel: "无损",
            specDetail: "16/44.1",
            dolbyAtmosLabel: nil,
            activeEqualizerName: nil
        )
        #expect(eqOff.audioSymbol == nil)
        #expect(eqOff.audioTitle == "无损")
        #expect(eqOff.audioDetail == nil)
        #expect(eqOff.separateEqualizerName == nil)

        // 普通有损曲目关闭音质标签但开启均衡器标签时，仍单独显示均衡器预设
        let eqOnly = NowPlayingAudioTagBadgePolicy.resolve(
            showsAudio: false,
            showsSymbol: true,
            detailMode: .specs,
            showsEqualizerBadge: true,
            quality: .standard,
            isTranscoded: false,
            qualityLabel: nil,
            specDetail: "AAC 256k",
            dolbyAtmosLabel: nil,
            activeEqualizerName: "人声"
        )
        #expect(!eqOnly.hasAudioTag)
        #expect(eqOnly.separateEqualizerName == "人声")

        #expect(NowPlayingAudioTagBadgePolicy.symbolName(for: .dsd, isTranscoded: false) == "waveform.circle")
        #expect(NowPlayingAudioTagBadgePolicy.symbolName(for: .hiRes, isTranscoded: true) == "waveform.path")
    }
}
