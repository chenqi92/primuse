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
        let dop = NowPlayingAudioInfoTextPolicy.output(
            sourceSampleRate: 5_644_800, outputSampleRate: 352_800, isDSDCarrier: true
        )
        #expect(dop == .init(rateText: "352.8kHz", match: .dopCarrier))
        let dopFallbackPCM = NowPlayingAudioInfoTextPolicy.output(
            sourceSampleRate: 5_644_800, outputSampleRate: 352_800, isDSDCarrier: false
        )
        #expect(dopFallbackPCM == .init(rateText: "352.8kHz", match: .resampled))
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
        #expect(specsWithEQ.audioSymbol == "waveform.circle.fill")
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

    @Test("Quality symbols are one waveform family: lossless, Hi-Res and DSD each get their own")
    func waveformSymbolFamily() {
        #expect(NowPlayingAudioTagBadgePolicy.symbolName(for: .lossless, isTranscoded: false) == "waveform")
        #expect(NowPlayingAudioTagBadgePolicy.symbolName(for: .hiRes, isTranscoded: false) == "waveform.circle.fill")
        #expect(NowPlayingAudioTagBadgePolicy.symbolName(for: .dsd, isTranscoded: false) == "waveform.circle")
        #expect(NowPlayingAudioTagBadgePolicy.symbolName(for: .standard, isTranscoded: false) == "waveform.path")
        let all = AudioQuality.allCases.map { NowPlayingAudioTagBadgePolicy.symbolName(for: $0, isTranscoded: false) }
        #expect(Set(all).count == all.count)
        #expect(all.allSatisfy { $0.hasPrefix("waveform") })
        #expect(NowPlayingAudioTagBadgePolicy.spatialAudioSymbolName == "person.wave.2.fill")
    }

    @Test("An M4A that carries Atmos gets the same badge, and the spec does not say it twice")
    func dolbyAtmosInFiles() {
        func song(_ codec: AudioFormat?) -> Song {
            Song(id: "song", title: "Song", fileFormat: .m4a, filePath: "song.m4a", sourceID: "navidrome-1", audioCodec: codec)
        }
        typealias Policy = NowPlayingAudioTagBadgePolicy
        #expect(Policy.showsDolbyAtmos(for: song(.eac3Atmos), isTranscoded: false))
        #expect(!Policy.showsDolbyAtmos(for: song(.eac3Atmos), isTranscoded: true))
        #expect(!Policy.showsDolbyAtmos(for: song(.eac3), isTranscoded: false))
        #expect(!Policy.showsDolbyAtmos(for: song(nil), isTranscoded: false))
        #expect(Policy.formatName(for: song(.eac3Atmos), showsDolbyAtmos: true) == "E-AC-3")
        #expect(Policy.formatName(for: song(.eac3Atmos), showsDolbyAtmos: false) == "Dolby Atmos (E-AC-3)")
        #expect(Policy.formatName(for: song(.eac3), showsDolbyAtmos: false) == "Dolby Digital Plus (E-AC-3)")
        #expect(Policy.tierBadges(for: song(.eac3Atmos), isTranscoded: false, content: .words).count == 1)
        #expect(Policy.tierBadges(for: song(.eac3), isTranscoded: false, content: .words).isEmpty)
    }

    @Test("Dolby Atmos from an offered version only counts for Apple Music catalog songs")
    func dolbyAtmosOnlyForAppleMusic() {
        let appleMusic = AppleMusicLibraryIdentity.sourceID
        let offers: [AudioVariant] = [.lossless, .dolbyAtmos]
        #expect(NowPlayingAudioTagBadgePolicy.showsDolbyAtmos(sourceID: appleMusic, audioVariants: offers, isTranscoded: false))
        // 本机文件、服务器源就算带着这组值也不标:本地引擎不按全景声渲染。
        #expect(!NowPlayingAudioTagBadgePolicy.showsDolbyAtmos(sourceID: "local-folder", audioVariants: offers, isTranscoded: false))
        #expect(!NowPlayingAudioTagBadgePolicy.showsDolbyAtmos(sourceID: "navidrome-1", audioVariants: [.dolbyAtmos], isTranscoded: false))
        #expect(!NowPlayingAudioTagBadgePolicy.showsDolbyAtmos(sourceID: appleMusic, audioVariants: [.lossless], isTranscoded: false))
        #expect(!NowPlayingAudioTagBadgePolicy.showsDolbyAtmos(sourceID: appleMusic, audioVariants: nil, isTranscoded: false))
        #expect(!NowPlayingAudioTagBadgePolicy.showsDolbyAtmos(sourceID: appleMusic, audioVariants: offers, isTranscoded: true))

        // 单独成一枚:规格那半截不再写全景声,没有规格时也不拿它顶上。
        for mode in NowPlayingAudioInfoDetailMode.allCases {
            let resolved = NowPlayingAudioTagBadgePolicy.resolve(
                showsAudio: true, showsSymbol: true, detailMode: mode, showsEqualizerBadge: false,
                quality: .lossless, isTranscoded: false, qualityLabel: "无损", specDetail: nil,
                dolbyAtmosLabel: "Dolby Atmos", activeEqualizerName: nil
            )
            #expect(resolved.audioTitle == "无损")
            #expect(resolved.audioDetail == nil)
            #expect(resolved.spatialTitle == "Dolby Atmos")
            #expect(resolved.spatialSymbol == NowPlayingAudioTagBadgePolicy.spatialAudioSymbolName)
            #expect(resolved.hasSpatialTag)
        }
        let lossyWithAtmos = NowPlayingAudioTagBadgePolicy.resolve(
            showsAudio: true, showsSymbol: false, detailMode: .hidden, showsEqualizerBadge: false,
            quality: .standard, isTranscoded: false, qualityLabel: nil, specDetail: "AAC",
            dolbyAtmosLabel: "Dolby Atmos", activeEqualizerName: nil
        )
        #expect(lossyWithAtmos.audioDetail == "AAC")
        #expect(lossyWithAtmos.spatialSymbol == nil)
        #expect(lossyWithAtmos.spatialTitle == "Dolby Atmos")
        // 档位关掉(showsAudio false)时全景声也不标;没有全景声时没有这一枚。
        let hidden = NowPlayingAudioTagBadgePolicy.resolve(
            showsAudio: false, showsSymbol: true, detailMode: .specs, showsEqualizerBadge: false,
            quality: .lossless, isTranscoded: false, qualityLabel: "无损", specDetail: nil,
            dolbyAtmosLabel: "Dolby Atmos", activeEqualizerName: nil
        )
        #expect(!hidden.hasAudioTag && !hidden.hasSpatialTag)
        let none = NowPlayingAudioTagBadgePolicy.resolve(
            showsAudio: true, showsSymbol: true, detailMode: .specs, showsEqualizerBadge: false,
            quality: .hiRes, isTranscoded: false, qualityLabel: "Hi-Res", specDetail: "24/96",
            dolbyAtmosLabel: nil, activeEqualizerName: nil
        )
        #expect(!none.hasSpatialTag)
    }

    @Test("Apple Music songs take their icon tier from the offered variants")
    func displayQualityFollowsAppleMusicVariants() {
        func song(_ variants: [AudioVariant]?, format: AudioFormat = .alac, sampleRate: Int? = nil) -> Song {
            Song(id: "s", title: "t", fileFormat: format, filePath: "am:1", sourceID: AppleMusicLibraryIdentity.sourceID,
                 sampleRate: sampleRate, audioVariants: variants)
        }
        #expect(NowPlayingAudioTagBadgePolicy.displayQuality(for: song([.lossless, .highResolutionLossless, .dolbyAtmos])) == .hiRes)
        #expect(NowPlayingAudioTagBadgePolicy.displayQuality(for: song([.lossless])) == .lossless)
        #expect(NowPlayingAudioTagBadgePolicy.displayQuality(for: song([.lossyStereo, .dolbyAtmos], format: .aac)) == .standard)
        // 没有版本信息时照旧按文件推。
        let flac = Song(id: "f", title: "t", fileFormat: .flac, filePath: "/a.flac", sourceID: "local",
                        sampleRate: 96_000, bitDepth: 24)
        #expect(NowPlayingAudioTagBadgePolicy.displayQuality(for: flac) == .hiRes)
    }

    @Test("Hiding the tier text or the icon never leaves an empty badge")
    func partsCanBeHiddenButNeverAll() {
        let iconOnly = NowPlayingAudioTagBadgePolicy.resolve(
            showsAudio: true, showsSymbol: true, showsTier: false, detailMode: .hidden, showsEqualizerBadge: false,
            quality: .hiRes, isTranscoded: false, qualityLabel: "Hi-Res", specDetail: "24/96",
            dolbyAtmosLabel: "Dolby Atmos", activeEqualizerName: nil
        )
        #expect(iconOnly.audioTitle == nil && iconOnly.audioDetail == nil)
        #expect(iconOnly.audioSymbol == "waveform.circle.fill")
        #expect(iconOnly.hasAudioTag)
        #expect(iconOnly.spatialTitle == nil && iconOnly.spatialSymbol != nil)

        let specsOnly = NowPlayingAudioTagBadgePolicy.resolve(
            showsAudio: true, showsSymbol: false, showsTier: false, detailMode: .specs, showsEqualizerBadge: false,
            quality: .lossless, isTranscoded: false, qualityLabel: "无损", specDetail: "16/44.1",
            dolbyAtmosLabel: nil, activeEqualizerName: nil
        )
        #expect(specsOnly.audioTitle == nil && specsOnly.audioDetail == "16/44.1" && specsOnly.audioSymbol == nil)

        // 三样都关:留下档位字,标签不变成空牌;全景声那一枚留文字。
        let allOff = NowPlayingAudioTagBadgePolicy.resolve(
            showsAudio: true, showsSymbol: false, showsTier: false, detailMode: .hidden, showsEqualizerBadge: false,
            quality: .lossless, isTranscoded: false, qualityLabel: "无损", specDetail: "16/44.1",
            dolbyAtmosLabel: "Dolby Atmos", activeEqualizerName: nil
        )
        #expect(allOff.audioTitle == "无损")
        #expect(allOff.spatialTitle == "Dolby Atmos" && allOff.spatialSymbol == nil)

        // 默认(档位字开着)和原来一样:等级、规格、图标。
        let defaults = NowPlayingAudioTagBadgePolicy.resolve(
            showsAudio: true, showsSymbol: true, detailMode: .specs, showsEqualizerBadge: false,
            quality: .lossless, isTranscoded: false, qualityLabel: "无损", specDetail: "16/44.1",
            dolbyAtmosLabel: nil, activeEqualizerName: nil
        )
        #expect(defaults.audioTitle == "无损" && defaults.audioDetail == "16/44.1" && defaults.audioSymbol == "waveform")
    }

    @Test("Tier colors map each quality to its own tone; lossy and transcoded stay neutral")
    func tierTones() {
        #expect(NowPlayingAudioTagTone.tone(for: .hiRes, isTranscoded: false) == .hiRes)
        #expect(NowPlayingAudioTagTone.tone(for: .lossless, isTranscoded: false) == .lossless)
        #expect(NowPlayingAudioTagTone.tone(for: .dsd, isTranscoded: false) == .dsd)
        #expect(NowPlayingAudioTagTone.tone(for: .standard, isTranscoded: false) == .neutral)
        #expect(NowPlayingAudioTagTone.tone(for: .hiRes, isTranscoded: true) == .neutral)
    }

    @Test("New badge styles round-trip; unknown stored values fall back to outlined")
    func tagStyles() {
        #expect(NowPlayingAudioTagStyle.allCases == [.outlined, .filled, .capsule, .gradient, .plain])
        for style in NowPlayingAudioTagStyle.allCases {
            #expect(NowPlayingAudioTagStyle.resolved(rawValue: style.rawValue) == style)
        }
        #expect(NowPlayingAudioTagStyle.resolved(rawValue: "neon") == .outlined)
        #expect(NowPlayingAudioTagStyle.resolved(rawValue: nil) == .outlined)
    }
}
