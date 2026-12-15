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
        goToArtist: "前往艺人",
        streamingQuality: "传输音质",
        albumAndArtist: "专辑 / 艺人",
        cancel: "取消"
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

    private typealias Policy = CarPlayAudioQualityPopupPolicy
    private let both = Policy.Navigation(hasAlbum: true, hasArtist: true)

    @Test("Lossless specs include output, with only a dismissal when no actions apply")
    func unsupportedSourceShowsDismissOnly() {
        let quality = CarPlayAudioQualityText(song: losslessSong(), transcodePlan: .original)
        let popup = Policy.presentation(
            quality: quality, outputSampleRateText: "96 kHz", supportsBitrateSwitching: false,
            activePreference: .kbps320, maximumActionCount: 1, labels: labels
        )
        #expect(popup.titleVariants == [
            "FLAC · 24bit/96kHz · 2304kbps\n音频输出: 96 kHz",
            "FLAC · 24bit/96kHz · 2304kbps",
            "FLAC · 24/96 · 2304k",
        ])
        #expect(popup.layout == .alert)
        #expect(popup.actions == [.init(title: "好", kind: .dismiss)])
    }

    @Test("A single-button alert limit still allows both destinations directly in a sheet")
    func destinationsDoNotRequireAnExtraStep() {
        let quality = CarPlayAudioQualityText(song: losslessSong(), transcodePlan: .original)
        for limit in 1...3 {
            let popup = Policy.presentation(
                quality: quality, outputSampleRateText: nil, supportsBitrateSwitching: false,
                activePreference: .original, maximumActionCount: limit, navigation: both, labels: labels
            )
            #expect(popup.layout == (limit < 3 ? .actionSheet : .alert))
            #expect(popup.actions.map(\.kind) == [.goToAlbum, .goToArtist, .dismiss])
            #expect(popup.titleVariants == ["FLAC · 24bit/96kHz · 2304kbps", "FLAC · 24/96 · 2304k"])
        }
    }

    @Test("A live transcode keeps its output and source specs and exposes every alternate bitrate")
    func transcodedStreamGroupsPresets() throws {
        let quality = CarPlayAudioQualityText(
            song: losslessSong(), transcodePlan: .transcode(bitRateKbps: 192, format: .mp3)
        )
        let popup = Policy.presentation(
            quality: quality, outputSampleRateText: "48 kHz", supportsBitrateSwitching: true,
            activePreference: .kbps192, maximumActionCount: 1, navigation: both, labels: labels
        )
        #expect(popup.layout == .actionSheet)
        #expect(popup.titleVariants.first == "MP3 · 192kbps · 音频输出 48 kHz\n原始文件: FLAC · 24bit/96kHz · 2304kbps")
        #expect(popup.titleVariants.contains("MP3 · 192kbps\n原始文件: FLAC · 24bit/96kHz · 2304kbps"))
        #expect(popup.titleVariants.last == "MP3 · 192k")
        #expect(popup.actions.map(\.title) == ["传输音质", "专辑 / 艺人", "取消"])
        guard case let .submenu(bitrates) = popup.actions.first?.kind,
              case let .submenu(destinations) = popup.actions.dropFirst().first?.kind else {
            Issue.record("Expected separate choices for streaming quality and destinations")
            return
        }
        #expect(destinations.actions.map(\.kind) == [.goToAlbum, .goToArtist, .dismiss])
        #expect(bitrates.actions.map(\.title) == ["原始音质 / 320 kbps", "256 kbps / 128 kbps", "✓ 192 kbps"])
        #expect(bitrates.actions.last?.kind == .dismiss)
        for action in bitrates.actions.dropLast() {
            guard case .submenu(let choices) = action.kind else {
                Issue.record("A pair of bitrates must open a separate choice")
                continue
            }
            #expect(choices.actions.dropLast().map(\.title).joined(separator: " / ") == action.title)
            #expect(choices.actions.last?.kind == .dismiss)
        }
    }

    @Test("When seven actions fit, no secondary menu is needed")
    func roomyAlertUsesDirectActions() {
        let popup = Policy.presentation(
            quality: CarPlayAudioQualityText(song: losslessSong(), transcodePlan: .original),
            outputSampleRateText: nil, supportsBitrateSwitching: true,
            activePreference: .original, maximumActionCount: 7, navigation: both, labels: labels
        )
        #expect(popup.layout == .alert)
        #expect(popup.actions.map(\.kind) == [
            .dismiss, .selectQuality(.kbps320), .selectQuality(.kbps256), .selectQuality(.kbps192),
            .selectQuality(.kbps128), .goToAlbum, .goToArtist
        ])
        #expect(popup.actions.first?.title == "✓ 原始音质")
    }

    @Test("Every popup fits, closes in one tap, and preserves all applicable choices",
          arguments: StreamQualityPreference.allCases)
    func reachableActions(active: StreamQualityPreference) {
        let quality = CarPlayAudioQualityText(song: losslessSong(), transcodePlan: .original)
        let destinations: [Policy.Navigation] = [
            .none, .init(hasAlbum: true, hasArtist: false), .init(hasAlbum: false, hasArtist: true), both
        ]
        for limit in 0...7 {
            for navigation in destinations {
                for switching in [true, false] {
                    let root = Policy.presentation(
                        quality: quality, outputSampleRateText: nil, supportsBitrateSwitching: switching,
                        activePreference: active, maximumActionCount: limit, navigation: navigation, labels: labels
                    )
                    var leaves: [Policy.ActionKind] = []
                    var checked: [String] = []
                    func visit(_ popup: Policy.Presentation, depth: Int) {
                        #expect(depth <= 3)
                        #expect(popup.titleVariants == root.titleVariants)
                        #expect(popup.actions.count <= (popup.layout == .alert ? max(1, limit) : 3))
                        #expect(popup.actions.filter(\.isCancelStyle).count == 1)
                        for action in popup.actions {
                            if action.isSelected { checked.append(action.title) }
                            switch action.kind {
                            case .submenu(let child): visit(child, depth: depth + 1)
                            case .dismiss: break
                            default: leaves.append(action.kind)
                            }
                        }
                    }
                    visit(root, depth: 1)
                    var expected: [Policy.ActionKind] = switching
                        ? StreamQualityPreference.allCases.filter { $0 != active }.map { .selectQuality($0) } : []
                    if navigation.hasAlbum { expected.append(.goToAlbum) }
                    if navigation.hasArtist { expected.append(.goToArtist) }
                    #expect(leaves == expected)
                    #expect(checked == (switching ? ["✓ " + labels.title(for: active)] : []))
                    if navigation.hasAlbum != navigation.hasArtist {
                        #expect(root.actions.contains { $0.kind == (navigation.hasAlbum ? .goToAlbum : .goToArtist) })
                    }
                }
            }
        }
    }
}
