import Testing
@testable import PrimuseKit

@Suite("CarPlay audio quality popup policy")
struct CarPlayAudioQualityPopupPolicyTests {
    private let labels = CarPlayAudioQualityPopupPolicy.Labels(
        original: "原始音质",
        kbps320: "320 kbps",
        kbps256: "256 kbps",
        kbps192: "192 kbps",
        kbps128: "128 kbps",
        ok: "好",
        originalFilePrefix: "原始文件",
        outputPrefix: "音频输出",
        fallbackTitle: "音质",
        goToAlbum: "前往专辑",
        goToArtist: "前往艺人"
    )

    private func losslessSong() -> Song {
        Song(
            id: "s1",
            title: "Track",
            duration: 210,
            fileFormat: .flac,
            filePath: "/songs/1.flac",
            sourceID: "navidrome-1",
            bitRate: 2_304,
            sampleRate: 96_000,
            bitDepth: 24
        )
    }

    @Test("Transcodable source offers horizontal bitrate buttons with active selection marked")
    func transcodableSourceHorizontalButtons() {
        let quality = CarPlayAudioQualityText(song: losslessSong(), transcodePlan: .original)
        let presentation = CarPlayAudioQualityPopupPolicy.presentation(
            quality: quality,
            outputSampleRateText: "96 kHz",
            supportsBitrateSwitching: true,
            activePreference: .original,
            maximumActionCount: 3,
            labels: labels
        )

        #expect(presentation.titleVariants == [
            "FLAC · 24bit/96kHz · 2304kbps\n音频输出: 96 kHz",
            "FLAC · 24bit/96kHz · 2304kbps",
            "FLAC · 24/96 · 2304k",
        ])
        #expect(presentation.actions == [
            .init(title: "✓ 原始音质", kind: .dismiss, isSelected: true, isCancelStyle: true),
            .init(title: "320 kbps", kind: .selectQuality(.kbps320), isSelected: false, isCancelStyle: false),
            .init(title: "128 kbps", kind: .selectQuality(.kbps128), isSelected: false, isCancelStyle: false),
        ])
    }

    @Test("Transcoded stream includes original file specs and preserves non-default active preset")
    func transcodedStreamKeepsActiveMiddlePreset() {
        let quality = CarPlayAudioQualityText(
            song: losslessSong(),
            transcodePlan: .transcode(bitRateKbps: 192, format: .mp3)
        )
        let presentation = CarPlayAudioQualityPopupPolicy.presentation(
            quality: quality,
            outputSampleRateText: "48 kHz",
            supportsBitrateSwitching: true,
            activePreference: .kbps192,
            maximumActionCount: 3,
            labels: labels
        )

        #expect(presentation.titleVariants.first == "MP3 · 192kbps · 音频输出 48 kHz\n原始文件: FLAC · 24bit/96kHz · 2304kbps")
        #expect(presentation.titleVariants.contains("MP3 · 192kbps\n原始文件: FLAC · 24bit/96kHz · 2304kbps"))
        #expect(presentation.titleVariants.last == "MP3 · 192k")
        #expect(presentation.actions.map(\.title) == ["原始音质", "✓ 192 kbps", "128 kbps"])
        #expect(presentation.actions.map(\.kind) == [
            .selectQuality(.original),
            .dismiss,
            .selectQuality(.kbps128),
        ])
        #expect(presentation.actions.map(\.isCancelStyle) == [false, true, false])
    }

    @Test("Non-transcodable source shows specs and single dismiss action")
    func unsupportedSourceShowsDismissOnly() {
        let quality = CarPlayAudioQualityText(song: losslessSong(), transcodePlan: .original)
        let presentation = CarPlayAudioQualityPopupPolicy.presentation(
            quality: quality,
            outputSampleRateText: nil,
            supportsBitrateSwitching: false,
            activePreference: .kbps320,
            maximumActionCount: 3,
            labels: labels
        )

        #expect(presentation.titleVariants == [
            "FLAC · 24bit/96kHz · 2304kbps",
            "FLAC · 24/96 · 2304k",
        ])
        #expect(presentation.actions == [
            .init(title: "好", kind: .dismiss, isSelected: false, isCancelStyle: true),
        ])
    }

    @Test("A one-button alert moves switchable sources to the list and larger limits expand presets")
    func respectsActionLimits() {
        let quality = CarPlayAudioQualityText(song: losslessSong(), transcodePlan: .original)
        let oneButton = CarPlayAudioQualityPopupPolicy.presentation(
            quality: quality,
            outputSampleRateText: nil,
            supportsBitrateSwitching: true,
            activePreference: .original,
            maximumActionCount: 1,
            labels: labels
        )
        // 弹窗只容一个键时码率选不了:推列表,各档都在。
        #expect(oneButton.layout == .list)
        #expect(oneButton.actions.map(\.title) == ["✓ 原始音质", "320 kbps", "256 kbps", "192 kbps", "128 kbps"])

        let twoButtons = CarPlayAudioQualityPopupPolicy.horizontalPresets(activePreference: .kbps128, limit: 2)
        #expect(twoButtons == [.original, .kbps128])

        let fourButtons = CarPlayAudioQualityPopupPolicy.horizontalPresets(activePreference: .kbps192, limit: 4)
        #expect(fourButtons == [.original, .kbps320, .kbps192, .kbps128])

        let allButtons = CarPlayAudioQualityPopupPolicy.horizontalPresets(activePreference: .original, limit: 5)
        #expect(allButtons == StreamQualityPreference.allCases)
    }

    private let both = CarPlayAudioQualityPopupPolicy.Navigation(hasAlbum: true, hasArtist: true)

    @Test("Without a destination the popup is exactly the bitrate alert it was")
    func noDestinationKeepsTheAlert() {
        let quality = CarPlayAudioQualityText(song: losslessSong(), transcodePlan: .original)
        for switching in [true, false] {
            for limit in 1...7 {
                func make(_ navigation: CarPlayAudioQualityPopupPolicy.Navigation) -> CarPlayAudioQualityPopupPolicy.Presentation {
                    CarPlayAudioQualityPopupPolicy.presentation(
                        quality: quality, outputSampleRateText: nil, supportsBitrateSwitching: switching,
                        activePreference: .kbps256, maximumActionCount: limit, navigation: navigation, labels: labels
                    )
                }
                let plain = make(.none)
                #expect(plain.layout == (switching && limit < 2 ? .list : .alert))
                #expect(plain.actions.allSatisfy { $0.kind != .goToAlbum && $0.kind != .goToArtist })
                // 有去处时码率那几个键一个不变:弹窗里原样在前,列表里各档全在。
                let withDestinations = make(both)
                let bitrateKinds = withDestinations.actions.map(\.kind).filter { $0 != .goToAlbum && $0 != .goToArtist }
                if plain.layout == .list {
                    #expect(withDestinations.layout == .list)
                    #expect(withDestinations.actions.prefix(plain.actions.count) == plain.actions[...])
                } else if withDestinations.layout == .alert {
                    #expect(Array(withDestinations.actions.prefix(plain.actions.count)) == plain.actions || !switching)
                    #expect(bitrateKinds == plain.actions.map(\.kind))
                } else if switching {
                    let everyPreset: [CarPlayAudioQualityPopupPolicy.ActionKind] = StreamQualityPreference.allCases.map {
                        $0 == .kbps256 ? .dismiss : .selectQuality($0)
                    }
                    #expect(bitrateKinds == everyPreset)
                }
            }
        }
    }

    @Test("Destinations join the alert when they fit after the OK-only specs popup")
    func destinationsFitBesideOK() {
        let quality = CarPlayAudioQualityText(song: losslessSong(), transcodePlan: .original)
        let both3 = CarPlayAudioQualityPopupPolicy.presentation(
            quality: quality, outputSampleRateText: nil, supportsBitrateSwitching: false,
            activePreference: .original, maximumActionCount: 3, navigation: both, labels: labels
        )
        #expect(both3.layout == .alert)
        #expect(both3.actions == [
            .init(title: "前往专辑", kind: .goToAlbum, isSelected: false, isCancelStyle: false),
            .init(title: "前往艺人", kind: .goToArtist, isSelected: false, isCancelStyle: false),
            .init(title: "好", kind: .dismiss, isSelected: false, isCancelStyle: true),
        ])
        let artistOnly = CarPlayAudioQualityPopupPolicy.presentation(
            quality: quality, outputSampleRateText: nil, supportsBitrateSwitching: false,
            activePreference: .original, maximumActionCount: 2,
            navigation: .init(hasAlbum: false, hasArtist: true), labels: labels
        )
        #expect(artistOnly.layout == .alert)
        #expect(artistOnly.actions.map(\.title) == ["前往艺人", "好"])
        // 两个去处加「好」超过两个键:改推列表,列表里只有去处(规格那一行由标题给)。
        let both2 = CarPlayAudioQualityPopupPolicy.presentation(
            quality: quality, outputSampleRateText: nil, supportsBitrateSwitching: false,
            activePreference: .original, maximumActionCount: 2, navigation: both, labels: labels
        )
        #expect(both2.layout == .list)
        #expect(both2.actions.map(\.kind) == [.goToAlbum, .goToArtist])
        #expect(both2.titleVariants == both3.titleVariants)
    }

    @Test("Switchable sources move to a list that keeps every bitrate and both destinations")
    func switchableSourceUsesListWhenTheAlertIsFull() {
        let quality = CarPlayAudioQualityText(
            song: losslessSong(), transcodePlan: .transcode(bitRateKbps: 320, format: .mp3)
        )
        let list = CarPlayAudioQualityPopupPolicy.presentation(
            quality: quality, outputSampleRateText: "48 kHz", supportsBitrateSwitching: true,
            activePreference: .kbps320, maximumActionCount: 3, navigation: both, labels: labels
        )
        #expect(list.layout == .list)
        #expect(list.actions.map(\.title) == ["原始音质", "✓ 320 kbps", "256 kbps", "192 kbps", "128 kbps", "前往专辑", "前往艺人"])
        #expect(list.actions.map(\.kind) == [
            .selectQuality(.original), .dismiss, .selectQuality(.kbps256), .selectQuality(.kbps192),
            .selectQuality(.kbps128), .goToAlbum, .goToArtist,
        ])
        #expect(list.titleVariants.first == "MP3 · 320kbps · 音频输出 48 kHz\n原始文件: FLAC · 24bit/96kHz · 2304kbps")
        // 车机允许的键够多(五档加两个去处)时仍是弹窗,码率在前。
        let roomy = CarPlayAudioQualityPopupPolicy.presentation(
            quality: quality, outputSampleRateText: nil, supportsBitrateSwitching: true,
            activePreference: .kbps320, maximumActionCount: 7, navigation: both, labels: labels
        )
        #expect(roomy.layout == .alert)
        #expect(roomy.actions.map(\.kind).suffix(2) == [.goToAlbum, .goToArtist])
        #expect(roomy.actions.count == 7)
    }

    @Test("Bitrate choices that do not fit go to the list even without a destination")
    func bitrateThatDoesNotFitUsesTheList() {
        let quality = CarPlayAudioQualityText(
            song: losslessSong(), transcodePlan: .transcode(bitRateKbps: 192, format: .mp3)
        )
        for limit in [0, 1] {
            let presentation = CarPlayAudioQualityPopupPolicy.presentation(
                quality: quality, outputSampleRateText: "48 kHz", supportsBitrateSwitching: true,
                activePreference: .kbps192, maximumActionCount: limit, navigation: .none, labels: labels
            )
            #expect(presentation.layout == .list)
            #expect(presentation.actions.map(\.kind) == [
                .selectQuality(.original), .selectQuality(.kbps320), .selectQuality(.kbps256), .dismiss, .selectQuality(.kbps128),
            ])
            #expect(presentation.actions.allSatisfy { $0.kind != .goToAlbum && $0.kind != .goToArtist })
            #expect(presentation.titleVariants.first == "MP3 · 192kbps · 音频输出 48 kHz\n原始文件: FLAC · 24bit/96kHz · 2304kbps")
        }
        // 两个码率键放得下时照旧是弹窗,只截档位。
        let two = CarPlayAudioQualityPopupPolicy.presentation(
            quality: quality, outputSampleRateText: nil, supportsBitrateSwitching: true,
            activePreference: .kbps192, maximumActionCount: 2, navigation: .none, labels: labels
        )
        #expect(two.layout == .alert)
        #expect(two.actions.map(\.title) == ["原始音质", "✓ 192 kbps"])
    }

    @Test("Without bitrate switching or a destination the popup stays an OK-only alert")
    func noSwitchingAndNoDestinationKeepsOKAlert() {
        let quality = CarPlayAudioQualityText(song: losslessSong(), transcodePlan: .original)
        for limit in [0, 1, 2, 3, 5] {
            let presentation = CarPlayAudioQualityPopupPolicy.presentation(
                quality: quality, outputSampleRateText: nil, supportsBitrateSwitching: false,
                activePreference: .kbps320, maximumActionCount: limit, navigation: .none, labels: labels
            )
            #expect(presentation.layout == .alert)
            #expect(presentation.actions == [.init(title: "好", kind: .dismiss, isSelected: false, isCancelStyle: true)])
        }
    }
}
