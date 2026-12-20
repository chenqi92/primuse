import Foundation
import Testing
@testable import PrimuseKit

@Suite("Audio quality formatting")
struct AudioQualityFormattingTests {
    @Test("Fullscreen describes the same transcoded stream as the playback badge")
    func immersiveQualityUsesTranscodedStream() throws {
        for format in StreamTranscodeFormat.allCases {
            for bitRate in [128, 192, 256, 320] {
                let plan = SourceTranscodePlan.transcode(bitRateKbps: bitRate, format: format)
                let line = ImmersiveAudioSpec.line(
                    format: "FLAC", sampleRate: 44_100, bitDepth: 24,
                    transcodePlan: plan
                )
                let stream = try #require(NowPlayingAudioInfoTextPolicy.transcodedStream(
                    plan: plan, sourceSampleRate: 44_100
                ))
                #expect(line == "\(format.displayName) \(bitRate)k")
                #expect(line == stream.tagDetail)
                #expect(!line.lowercased().contains("hi-res"))
                #expect(!line.contains("FLAC"))
            }
        }
    }

    @Test("Fullscreen follows changes between original and transcoded playback")
    func immersiveQualityFollowsPlaybackPlan() {
        let plans: [SourceTranscodePlan] = [
            .original, .transcode(bitRateKbps: 320, format: .opus),
            .transcode(bitRateKbps: 192, format: .aac), .original
        ]
        let lines = plans.map {
            ImmersiveAudioSpec.line(
                format: "FLAC", sampleRate: 44_100, bitDepth: 24, transcodePlan: $0
            )
        }
        #expect(lines == ["hi-res 44.1/24 flac", "Opus 320k", "AAC 192k", "hi-res 44.1/24 flac"])
    }

    @Test("Fullscreen preserves original specs and handles missing metadata")
    func immersiveOriginalQuality() {
        #expect(ImmersiveAudioSpec.line(format: "FLAC", sampleRate: 96_000, bitDepth: 24)
                == "hi-res 96/24 flac")
        #expect(ImmersiveAudioSpec.line(format: "ALAC", sampleRate: 44_100, bitDepth: 16)
                == "44.1/16 alac")
        #expect(ImmersiveAudioSpec.line(format: "—", sampleRate: nil, bitDepth: nil) == "—")
        #expect(ImmersiveAudioSpec.line(
            format: "—", sampleRate: nil, bitDepth: nil,
            transcodePlan: .transcode(bitRateKbps: 320, format: .opus)
        ) == "Opus 320k")
        #expect(ImmersiveAudioSpec.line(
            format: "FLAC", sampleRate: 44_100, bitDepth: 24,
            transcodePlan: .transcode(bitRateKbps: 0, format: .opus)
        ) == "hi-res 44.1/24 flac")
    }

    @Test("Fullscreen keeps catalog variants on original playback only")
    func immersiveCatalogVariants() {
        let variants: [AudioVariant] = [.highResolutionLossless, .dolbyAtmos]
        #expect(ImmersiveAudioSpec.line(
            format: "ALAC", sampleRate: nil, bitDepth: nil, audioVariants: variants
        ) == "alac \(PMString(AudioVariant.highResolutionLossless.localizationKey)) \(PMString(AudioVariant.dolbyAtmos.localizationKey))")
        #expect(ImmersiveAudioSpec.line(
            format: "ALAC", sampleRate: nil, bitDepth: nil, audioVariants: variants,
            transcodePlan: .transcode(bitRateKbps: 256, format: .aac)
        ) == "AAC 256k")
    }

    @Test func transcodedQualityUsesSelectedCodecAndOpusOutputRate() throws {
        let song = makeSong(bitRate: 1411, sampleRate: 44_100, bitDepth: 16)
        for format in StreamTranscodeFormat.allCases {
            let plan = SourceTranscodePlan.transcode(bitRateKbps: 128, format: format)
            let text = CarPlayAudioQualityText(song: song, transcodePlan: plan)
            #expect(text.badgeLines == [format.displayName, format == .opus ? "48kHz" : "44.1kHz"])
            #expect(text.details.contains("128kbps"))
            let stream = try #require(NowPlayingAudioInfoTextPolicy.transcodedStream(plan: plan, sourceSampleRate: song.sampleRate))
            #expect(stream.sampleRate == (format == .opus ? 48_000 : 44_100))
        }
    }

    @Test func carPlayQualityUsesTranscodedStreamInsteadOfOriginalHiResFile() {
        let song = makeSong(bitRate: 4608, sampleRate: 96_000, bitDepth: 24)
        let original = CarPlayAudioQualityText(song: song, transcodePlan: .original)
        #expect(original.badgeLines == ["FLAC", "24/96"])
        let transcoded = CarPlayAudioQualityText(song: song, transcodePlan: .transcode(bitRateKbps: 192))
        #expect(transcoded.badgeLines == ["MP3"])
        #expect(transcoded.details == "MP3 · 192kbps")
    }

    @Test func carPlayQualityDoesNotClaimAnAppleMusicPlaybackFormat() {
        var song = makeSong(sampleRate: 192_000, bitDepth: 24)
        song.sourceID = AppleMusicLibraryIdentity.sourceID
        song.audioVariants = [.highResolutionLossless, .dolbyAtmos]
        let quality = CarPlayAudioQualityText(song: song, transcodePlan: .original)
        #expect(quality.badgeLines.isEmpty)
        #expect(quality.badgeSymbol == "waveform.badge.magnifyingglass")
        #expect(quality.details == "Apple Music")

        let active = CarPlayAudioQualityText(
            song: song, transcodePlan: .original,
            appleMusicBadge: ("waveform", AudioQuality.lossless.displayName)
        )
        #expect(active.symbol(for: .audioBadge) == "waveform")
        #expect(active.symbol(for: .audioQuality) == "waveform")
        #expect(active.details == "Apple Music · \(AudioQuality.lossless.displayName)")
        for style in CarPlayTopRightAudioInfoStyle.allCases {
            #expect(active.topRightTitle(style: style) == AudioQuality.lossless.displayName)
        }
        for action in [CarPlayNowPlayingAction.audioFormat, .audioBitRate, .audioResolution] {
            #expect(active.lines(for: action) == ["—"])
        }

        let hiRes = CarPlayAudioQualityText(song: song, transcodePlan: .original, appleMusicBadge: (nil, "Hi-Res"))
        for action in [CarPlayNowPlayingAction.audioBadge, .audioQuality] {
            #expect(hiRes.symbol(for: action) == nil)
            #expect(hiRes.lines(for: action) == ["Hi-", "Res"])
        }
        #expect(hiRes.summary == "Hi-Res")
    }

    @Test func carPlayQualityHandlesDSDMissingMetadataAndEffectiveBitDepth() {
        var song = makeSong(sampleRate: 44_100, bitDepth: 24)
        song.effectiveBitDepth = 16
        #expect(CarPlayAudioQualityText(song: song, transcodePlan: .original).badgeLines == ["FLAC", "16/44.1"])
        #expect(CarPlayAudioQualityText(song: song, transcodePlan: .original).details == "FLAC · 16bit/44.1kHz")
        song.fileFormat = .dsf
        song.sampleRate = 2_822_400
        #expect(CarPlayAudioQualityText(song: song, transcodePlan: .original).badgeLines == ["DSF", "DSD64"])
        #expect(CarPlayAudioQualityText(song: song, transcodePlan: .original).details.contains("DSD64"))
        let missing = CarPlayAudioQualityText(song: makeSong(), transcodePlan: .original)
        #expect(missing.badgeLines == ["FLAC"])
        #expect(missing.details == "FLAC")
    }

    @Test func carPlayFieldsFollowTrackAndTranscodeChangesWithoutInventingValues() {
        let song = makeSong(bitRate: 2304, sampleRate: 96_000, bitDepth: 24)
        let original = CarPlayAudioQualityText(song: song, transcodePlan: .original)
        #expect(original.lines(for: .audioFormat) == ["FLAC"])
        #expect(original.lines(for: .audioBitRate) == ["2304", "kbps"])
        #expect(original.lines(for: .audioResolution) == ["24bit", "96kHz"])
        #expect(original.summary == "FLAC · 24/96 · 2304k")
        let stream = CarPlayAudioQualityText(song: song, transcodePlan: .transcode(bitRateKbps: 192))
        #expect(stream.lines(for: .audioFormat) == ["MP3"])
        #expect(stream.lines(for: .audioBitRate) == ["192", "kbps"])
        #expect(stream.lines(for: .audioResolution) == ["—"])
        #expect(stream.sourceDetails == original.details)
        let missing = CarPlayAudioQualityText(song: makeSong(bitRate: 0, sampleRate: -1, bitDepth: 0), transcodePlan: .original)
        #expect(missing.lines(for: .audioBitRate) == ["—"])
        #expect(missing.lines(for: .audioResolution) == ["—"])
        var music = song
        music.sourceID = AppleMusicLibraryIdentity.sourceID
        let unknown = CarPlayAudioQualityText(song: music, transcodePlan: .transcode(bitRateKbps: 192))
        #expect(unknown.details == "Apple Music")
        #expect(unknown.sourceDetails == nil)
        for field in [CarPlayNowPlayingAction.audioFormat, .audioBitRate, .audioResolution] {
            #expect(unknown.lines(for: field) == ["—"])
        }
    }

    @Test func carPlayAudioBadgeAndTopRightStylesFollowQualityAndTranscoding() {
        let hiRes = makeSong(bitRate: 2304, sampleRate: 96_000, bitDepth: 24)
        let hiResText = CarPlayAudioQualityText(song: hiRes, transcodePlan: .original)
        #expect(hiResText.symbol(for: .audioBadge) == nil)
        #expect(hiResText.lines(for: .audioBadge) == ["Hi-", "Res"])
        #expect(hiResText.lines(for: .audioQuality) == ["FLAC", "24/96"])
        #expect(hiResText.topRightTitle(style: .specs) == "FLAC · 24/96 · 2304k")
        #expect(hiResText.topRightTitle(style: .badge) == "Hi-Res")
        #expect(hiResText.topRightTitle(style: .badgeAndSpecs) == "Hi-Res · 24/96")

        var padded = makeSong(bitRate: 1411, sampleRate: 44_100, bitDepth: 24)
        padded.effectiveBitDepth = 16
        let losslessText = CarPlayAudioQualityText(song: padded, transcodePlan: .original)
        #expect(losslessText.symbol(for: .audioBadge) == "waveform")
        #expect(losslessText.topRightTitle(style: .badge) == AudioQuality.lossless.displayName)
        #expect(losslessText.topRightTitle(style: .badgeAndSpecs) == "\(AudioQuality.lossless.displayName) · 16/44.1")

        var dsd = makeSong(sampleRate: 2_822_400)
        dsd.fileFormat = .dsf
        let dsdText = CarPlayAudioQualityText(song: dsd, transcodePlan: .original)
        #expect(dsdText.symbol(for: .audioBadge) == nil)
        #expect(dsdText.lines(for: .audioBadge) == ["DSD"])
        #expect(dsdText.topRightTitle(style: .badge) == "DSD")
        #expect(dsdText.topRightTitle(style: .badgeAndSpecs) == "DSD64")

        let transcoded = CarPlayAudioQualityText(song: hiRes, transcodePlan: .transcode(bitRateKbps: 192))
        #expect(transcoded.symbol(for: .audioBadge) == nil)
        #expect(transcoded.lines(for: .audioBadge) == ["MP3"])
        #expect(transcoded.topRightTitle(style: .badge) == "MP3")
        #expect(transcoded.topRightTitle(style: .badgeAndSpecs) == "MP3 · 192k")

        var hybrid = makeSong(bitRate: 320, sampleRate: 44_100)
        hybrid.fileFormat = .wv
        hybrid.audioCodec = .wavpackHybrid
        let hybridText = CarPlayAudioQualityText(song: hybrid, transcodePlan: .original)
        #expect(hybridText.symbol(for: .audioBadge) == "waveform.path")
        #expect(hybridText.topRightTitle(style: .badge) == AudioFormat.wavpackHybrid.displayName)
        #expect(hybridText.topRightTitle(style: .badgeAndSpecs) == "\(AudioFormat.wavpackHybrid.displayName) · 320k")

        var appleMusic = hiRes
        appleMusic.sourceID = AppleMusicLibraryIdentity.sourceID
        let appleText = CarPlayAudioQualityText(song: appleMusic, transcodePlan: .original)
        #expect(appleText.symbol(for: .audioBadge) == "waveform.badge.magnifyingglass")
        for style in CarPlayTopRightAudioInfoStyle.allCases {
            #expect(appleText.topRightTitle(style: style).isEmpty)
        }
    }

    @Test("Formats sample rate and bit depth")
    func qualitySpec() {
        let song = makeSong(sampleRate: 44_100, bitDepth: 24)

        #expect(song.formattedSampleRate == "44.1 kHz")
        #expect(song.formattedBitDepth == "24 bit")
        #expect(song.qualitySpecText == "44.1 kHz / 24 bit")
    }

    @Test("Formats integer sample rates without a decimal")
    func integerSampleRate() {
        #expect(makeSong(sampleRate: 96_000).formattedSampleRate == "96 kHz")
    }

    @Test("Treats song bitrate as kbps")
    func bitRateUnit() {
        #expect(makeSong(bitRate: 320).formattedBitRate == "320 kbps")

        let highBitRate = makeSong(bitRate: 9_216).formattedBitRate ?? ""
        #expect(highBitRate.filter(\.isNumber) == "9216")
        #expect(highBitRate.hasSuffix(" kbps"))
    }

    @Test("Hides missing or invalid audio values")
    func invalidValues() {
        let song = makeSong(bitRate: 0, sampleRate: -1, bitDepth: 0)

        #expect(song.formattedBitRate == nil)
        #expect(song.formattedSampleRate == nil)
        #expect(song.formattedBitDepth == nil)
        #expect(song.qualitySpecText == nil)
    }

    private func makeSong(
        bitRate: Int? = nil,
        sampleRate: Int? = nil,
        bitDepth: Int? = nil
    ) -> Song {
        Song(
            id: "test-song",
            title: "Test",
            fileFormat: .flac,
            filePath: "test.flac",
            sourceID: "test-source",
            bitRate: bitRate,
            sampleRate: sampleRate,
            bitDepth: bitDepth
        )
    }
}
