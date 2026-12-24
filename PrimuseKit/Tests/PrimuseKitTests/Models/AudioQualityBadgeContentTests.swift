import Testing
@testable import PrimuseKit

@Suite("Audio quality badge content")
struct AudioQualityBadgeContentTests {
    typealias Policy = NowPlayingAudioTagBadgePolicy

    private func song(
        _ format: AudioFormat, sampleRate: Int? = 44_100, bitDepth: Int? = 16,
        sourceID: String = "attic-nas", variants: [AudioVariant]? = nil
    ) -> Song {
        Song(
            id: "badge-\(format.rawValue)", title: "Paper Lantern", albumTitle: "Quiet Harbor", artistName: "Mira Vale",
            duration: 214, fileFormat: format, filePath: "/Quiet Harbor/01.\(format.rawValue)", sourceID: sourceID,
            sampleRate: sampleRate, bitDepth: bitDepth, audioVariants: variants
        )
    }

    @Test("Stored choices survive; anything unknown keeps the look a place always had")
    func storedValues() {
        // 存进设置里的值,改了名字就等于把别人选好的样子丢掉。
        #expect(AudioQualityBadgeContent.allCases.map(\.rawValue) == ["words", "symbolAndWords", "symbolOnly"])
        #expect(AudioQualityBadgeContent.televisionDefault == .symbolAndWords)
        for content in AudioQualityBadgeContent.allCases {
            #expect(AudioQualityBadgeContent.resolved(rawValue: content.rawValue, fallback: .words) == content)
        }
        for stored in [nil, "", "hologram"] as [String?] {
            #expect(AudioQualityBadgeContent.resolved(rawValue: stored, fallback: .words) == .words)
            #expect(AudioQualityBadgeContent.resolved(rawValue: stored, fallback: .symbolAndWords) == .symbolAndWords)
        }
    }

    @Test("Text, icon and text, or icon only; the spoken name is always there")
    func contentOfOneBadge() {
        for quality in [AudioQuality.lossless, .hiRes, .dsd] {
            let symbol = Policy.symbolName(for: quality, isTranscoded: false)
            let words = Policy.tierBadge(for: quality, content: .words)
            #expect(words.symbol == nil && words.words == quality.displayName)
            let both = Policy.tierBadge(for: quality, content: .symbolAndWords)
            #expect(both.symbol == symbol && both.words == quality.displayName)
            let icon = Policy.tierBadge(for: quality, content: .symbolOnly)
            #expect(icon.symbol == symbol && icon.words == nil)
            for badge in [words, both, icon] {
                #expect(badge.spokenName == quality.displayName)
            }
        }
        // 只画图标时三档也分得开。
        let symbols = [AudioQuality.lossless, .hiRes, .dsd].map { Policy.tierBadge(for: $0, content: .symbolOnly).symbol }
        #expect(Set(symbols).count == 3)
    }

    @Test("Lossless, Hi-Res and DSD songs get one badge, lossy songs and transcoded streams none")
    func badgesFollowTheFile() {
        let expectations: [(Song, AudioQuality)] = [
            (song(.flac), .lossless),
            (song(.flac, sampleRate: 96_000, bitDepth: 24), .hiRes),
            (song(.dsf, sampleRate: 2_822_400, bitDepth: 1), .dsd),
        ]
        for (song, quality) in expectations {
            #expect(Policy.tierBadges(for: song, isTranscoded: false, content: .symbolAndWords)
                == [Policy.tierBadge(for: quality, content: .symbolAndWords)])
            #expect(Policy.tierBadges(for: song, isTranscoded: true, content: .symbolAndWords).isEmpty)
        }
        #expect(Policy.tierBadges(for: song(.mp3), isTranscoded: false, content: .symbolOnly).isEmpty)
    }

    @Test("Apple Music songs use the tier they are offered in, Dolby Atmos gets its own badge")
    func appleMusicVariants() {
        let variants: [AudioVariant] = [.lossyStereo, .lossless, .highResolutionLossless, .dolbyAtmos]
        let catalog = song(
            .alac, sampleRate: nil, bitDepth: nil, sourceID: AppleMusicLibraryIdentity.sourceID, variants: variants
        )
        let badges = Policy.tierBadges(for: catalog, isTranscoded: false, content: .symbolAndWords)
        #expect(badges.map(\.words) == [
            PMString(AudioVariant.highResolutionLossless.localizationKey),
            PMString(AudioVariant.dolbyAtmos.localizationKey),
        ])
        #expect(badges.map(\.symbol) == [
            Policy.symbolName(for: .hiRes, isTranscoded: false), Policy.spatialAudioSymbolName,
        ])
        #expect(Set(badges.map(\.id)).count == badges.count)

        let icons = Policy.tierBadges(for: catalog, isTranscoded: false, content: .symbolOnly)
        #expect(icons.allSatisfy { $0.words == nil && $0.symbol != nil && !$0.spokenName.isEmpty })

        // 别的来源就算带着这组值也不标全景声:自己的引擎不按全景声渲染。
        let copy = song(.alac, sampleRate: nil, bitDepth: nil, variants: variants)
        #expect(Policy.tierBadges(for: copy, isTranscoded: false, content: .words).count == 1)
    }

    @Test("The tier name is the one the player tag writes")
    func tierNames() {
        #expect(Policy.tierName(for: song(.flac), isTranscoded: false) == AudioQuality.lossless.displayName)
        #expect(Policy.tierName(for: song(.mp3), isTranscoded: false) == nil)
        #expect(Policy.tierName(for: song(.flac), isTranscoded: true) == nil)
        #expect(Policy.tierName(for: song(.aac, variants: [.lossyStereo]), isTranscoded: false) == nil)
        #expect(Policy.tierName(for: song(.alac, variants: [.lossless]), isTranscoded: false)
            == PMString(AudioVariant.lossless.localizationKey))
    }
}
