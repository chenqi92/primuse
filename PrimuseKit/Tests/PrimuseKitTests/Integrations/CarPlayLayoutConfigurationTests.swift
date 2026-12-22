import Foundation
import Testing
@testable import PrimuseKit

struct CarPlayLayoutConfigurationTests {
    @Test func transportChoicesFollowPhonePerSideAndSurvivePresetChanges() throws {
        typealias Policy = NowPlayingSkipControlsPolicy
        var layout = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: Data("{}".utf8))
        func actions(_ content: Policy.Content, chapters: Bool = false, skipMusic: Bool = false) -> [Policy.Action] {
            let pair = Policy.actions(content: content, audiobookUsesChapters: chapters, musicUsesSkip: skipMusic,
                                      backwardSeconds: 15, forwardSeconds: 10, carPlay: layout)
            return [pair.backward, pair.forward]
        }
        #expect(actions(.music) == [.track, .track])
        #expect(actions(.audiobook) == [.skip(15), .skip(10)])
        #expect(actions(.audiobook, chapters: true) == [.chapter, .chapter])

        layout.musicTransport.backward = .track
        layout.musicTransport.forward = .skip(45)
        layout.audiobookTransport.backward = .skip(30)
        layout.apply(.focus)
        layout = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: JSONEncoder().encode(layout))
        #expect(layout.matchingPreset == .focus)
        #expect(actions(.music, skipMusic: true) == [.track, .skip(45)])
        #expect(actions(.audiobook) == [.skip(30), .skip(10)])
        #expect(actions(.audiobook, chapters: true) == [.skip(30), .chapter])
        layout.audiobookTransport.backward = .track
        #expect(actions(.audiobook) == [.track, .skip(10)])
        #expect(actions(.podcast) == [.skip(15), .skip(30)])
        #expect(actions(.liveRadio, skipMusic: true) == [.track, .track])
        #expect(actions(.other, skipMusic: true) == [.track, .track])
    }

    @Test func independentPodcastRadioAndShortcutsPreserveExplicitEmptyAndLegacyChoices() throws {
        let legacy = Data(#"{"customSpokenWordButtons":["like","playbackRate"]}"#.utf8)
        var layout = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: legacy)
        #expect(layout.nowPlayingButtons(for: .podcast) == [.like, .playbackRate])
        layout.setNowPlayingButtons([.slowerPlaybackRate, .resumeMusic, .bookmark], for: .spokenWord)
        layout.setNowPlayingButtons([.lastStation, .favoriteStation, .lastStation, .skipForward], for: .radio)
        layout.quickPlaylistID = "road"
        layout.podcastTransport.backward = .track
        layout.shortcutOrder = [.podcast, .radio, .music, .spokenWord]
        layout.hiddenShortcutSpaces = [.radio]
        layout.apply(.artwork)
        let copy = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: JSONEncoder().encode(layout))
        #expect(copy == layout)
        #expect(copy.visibleNowPlayingButtons(for: .radio, supportsPlaybackRate: false) == [.lastStation, .favoriteStation])
        #expect(copy.visibleNowPlayingButtons(for: .spokenWord, supportsPlaybackRate: false) == [.resumeMusic, .bookmark])
        #expect(copy.nowPlayingButtons(for: .podcast) == [.like, .playbackRate])
        let controls = NowPlayingSkipControlsPolicy.actions(content: .podcast, audiobookUsesChapters: true,
            musicUsesSkip: true, backwardSeconds: 5, forwardSeconds: 10, carPlay: copy)
        #expect(controls.backward == .track && controls.forward == .skip(30))
        layout.setNowPlayingButtons([], for: .podcast)
        #expect(try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: JSONEncoder().encode(layout))
            .nowPlayingButtons(for: .podcast).isEmpty)
        let malformed = Data(#"{"shortcutOrder":["radio","radio","future","ambient"],"hiddenShortcutSpaces":["music","future"]}"#.utf8)
        let recovered = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: malformed)
        #expect(recovered.shortcutOrder == [.radio, .music, .spokenWord, .podcast])
        #expect(recovered.hiddenShortcutSpaces == [.music])
    }

    @Test func invalidTransportChoicesOnlyResetTheAffectedSide() throws {
        let data = Data("""
        {"musicTransport":{"backward":{"chapter":{}},"forward":{"skip":{"_0":30}}},
         "audiobookTransport":{"backward":{"future":{}},"forward":{"skip":{"_0":-10}}}}
        """.utf8)
        let config = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: data)
        #expect(config.musicTransport.backward == nil)
        #expect(config.musicTransport.forward == .skip(30))
        #expect(config.audiobookTransport == CarPlayTransportButtons())
    }

    @Test func recommendedLayoutHasCompactShortcutsAndBoundedArtworkRows() throws {
        let configuration = CarPlayLayoutConfiguration.recommended
        #expect(configuration.blocks.map(\.kind) == [.shortcuts, .recentlyPlayed, .forYou, .playlists])
        #expect(configuration.blocks.first?.style == .list)
        #expect(configuration.blocks.first?.itemLimit == 5)
        #expect(configuration.blocks.dropFirst().allSatisfy { $0.style == .covers && $0.columns == 2 && $0.itemLimit == 6 })
        #expect(configuration.visibleTabs(maximumCount: 4).count == 4)
        #expect(try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: JSONEncoder().encode(configuration)) == configuration)
    }

    @Test func olderLayoutsGainFiveButtonsWithoutChangingTheirPresentation() throws {
        let config = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: Data(#"{"browseStyle":"covers","minimalNowPlaying":true}"#.utf8))
        #expect(config.nowPlayingButtons(isSpokenWord: false) == [.shuffle, .repeatMode, .like, .audioQuality, .audioBitRate])
        #expect(config.nowPlayingButtons(isSpokenWord: true) == [.skipBackward, .slowerPlaybackRate, .playbackRate, .fasterPlaybackRate, .skipForward])
        #expect(config.browseStyle == .covers)
        #expect(config.visibleNowPlayingButtons(isSpokenWord: false, isLiveRadio: false, supportsPlaybackRate: true).isEmpty)
    }

    @Test func buttonDecodingKeepsKnownActionsAndHonorsEmptySelection() throws {
        let data = Data(#"{"customNowPlayingButtons":["queue","future","audioQuality","queue","like","album","shuffle","repeatMode"],"customSpokenWordButtons":[]}"#.utf8)
        let config = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: data)
        #expect(config.nowPlayingButtons(isSpokenWord: false) == [.queue, .audioQuality, .like, .album, .shuffle])
        #expect(config.nowPlayingButtons(isSpokenWord: true).isEmpty)
        let restored = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: JSONEncoder().encode(config))
        #expect(restored == config)
    }

    @Test func playbackContextFiltersUnavailableActionsWithoutChangingSavedButtons() {
        var config = CarPlayLayoutConfiguration()
        config.customSpokenWordButtons = [.queue, .playbackRate, .shuffle, .repeatMode, .audioQuality, .like]
        #expect(config.visibleNowPlayingButtons(isSpokenWord: true, isLiveRadio: false, supportsPlaybackRate: false) == [.audioQuality, .like])
        #expect(config.visibleNowPlayingButtons(isSpokenWord: true, isLiveRadio: false, supportsPlaybackRate: true) == [.playbackRate, .audioQuality, .like])
        #expect(config.visibleNowPlayingButtons(isSpokenWord: false, isLiveRadio: true, supportsPlaybackRate: true)
            == [.favoriteStation, .stationList, .lastStation, .voiceBoost])
    }

    /// #423:听书默认「快退 − 速度 + 快进」,三颗调速键跟着能不能变速一起出现、一起收起;
    /// 音乐的默认按钮不变,也不提供调速键。
    @Test func spokenWordDefaultsPairTheRateWithStepButtons() throws {
        let config = CarPlayLayoutConfiguration()
        #expect(config.visibleNowPlayingButtons(isSpokenWord: true, isLiveRadio: false, supportsPlaybackRate: true)
            == [.skipBackward, .slowerPlaybackRate, .playbackRate, .fasterPlaybackRate, .skipForward])
        #expect(config.visibleNowPlayingButtons(isSpokenWord: true, isLiveRadio: false, supportsPlaybackRate: false)
            == [.skipBackward, .skipForward])
        #expect(config.nowPlayingButtons(isSpokenWord: false) == [.shuffle, .repeatMode, .like, .audioQuality, .audioBitRate])
        #expect(!CarPlayNowPlayingAction.available(isSpokenWord: false).contains { $0.isPlaybackRateControl })
        #expect(CarPlayNowPlayingAction.available(isSpokenWord: true).filter(\.isPlaybackRateControl)
            == [.slowerPlaybackRate, .playbackRate, .fasterPlaybackRate])
        // 自己排过按钮的人照旧,新键要自己加;存下来的新键能读回来,音乐那份里出现也会被滤掉。
        var custom = config
        custom.customSpokenWordButtons = [.playbackRate, .like]
        #expect(custom.nowPlayingButtons(isSpokenWord: true) == [.playbackRate, .like])
        custom.customSpokenWordButtons = [.fasterPlaybackRate, .slowerPlaybackRate]
        custom.customNowPlayingButtons = [.slowerPlaybackRate, .like]
        let restored = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: JSONEncoder().encode(custom))
        #expect(restored.nowPlayingButtons(isSpokenWord: true) == [.fasterPlaybackRate, .slowerPlaybackRate])
        #expect(restored.nowPlayingButtons(isSpokenWord: false) == [.like])
    }

    @Test func playbackDisplayChoicesRoundTripAndOldLayoutsPreservePhoneLyricsPreference() throws {
        let old = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: Data("{}".utf8))
        #expect(old.lyricsPosition == .followPhone)
        #expect(old.topRightAction == .queue)
        #expect(old.topRightAudioInfoStyle == .badgeAndSpecs)
        #expect(!old.lyricsPosition.isEnabled(phoneEnabled: false))
        #expect(old.lyricsPosition.isEnabled(phoneEnabled: true))
        var config = old
        config.lyricsPosition = .title
        config.topRightAction = .audioInfo
        config.topRightAudioInfoStyle = .badgeAndSpecs
        config.customNowPlayingButtons = [.audioBadge, .audioFormat, .audioBitRate, .audioResolution, .queue]
        #expect(try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: JSONEncoder().encode(config)) == config)
        let unknown = try JSONDecoder().decode(CarPlayLayoutConfiguration.self,
            from: Data(#"{"lyricsPosition":"future","topRightAction":"future","topRightAudioInfoStyle":"future"}"#.utf8))
        #expect(unknown.lyricsPosition == .followPhone)
        #expect(unknown.topRightAction == .queue)
        #expect(unknown.topRightAudioInfoStyle == .badgeAndSpecs)
        #expect(CarPlayNowPlayingAction.available(isSpokenWord: false).contains(.audioBadge))
        #expect(CarPlayNowPlayingAction.available(isSpokenWord: true).contains(.audioBadge))
    }

    @Test func queueDeduplicationPreservesSavedChoiceForOtherTopRightActions() {
        var config = CarPlayLayoutConfiguration()
        config.setNowPlayingButtons([.queue, .audioQuality], isSpokenWord: false)
        #expect(config.visibleNowPlayingButtons(isSpokenWord: false, isLiveRadio: false, supportsPlaybackRate: true) == [.audioQuality])
        for action in [CarPlayTopRightAction.album, .audioInfo, .more, .hidden] {
            config.topRightAction = action
            #expect(config.visibleNowPlayingButtons(isSpokenWord: false, isLiveRadio: false, supportsPlaybackRate: true) == [.queue, .audioQuality])
        }
        #expect(config.customNowPlayingButtons == [.queue, .audioQuality])
    }

    @Test func changingPresetsPreservesSeparateButtonChoices() {
        var config = CarPlayLayoutConfiguration()
        config.setNowPlayingButtons([.audioQuality, .like], isSpokenWord: false)
        config.setNowPlayingButtons([.queue, .skipBackward], isSpokenWord: true)
        config.apply(.focus)
        config.apply(.quickPlay)
        #expect(config.nowPlayingButtons(isSpokenWord: false) == [.audioQuality, .like])
        #expect(config.nowPlayingButtons(isSpokenWord: true) == [.queue, .skipBackward])
        #expect(config.matchingPreset == .quickPlay)
    }

    @Test func songActionsAndArtistCanBeSavedBesideAlbumForMusic() throws {
        var config = CarPlayLayoutConfiguration()
        config.setNowPlayingButtons([.songActions, .artist, .album], isSpokenWord: false)
        config.setNowPlayingButtons([.songActions, .artist, .like], isSpokenWord: true)
        let restored = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: JSONEncoder().encode(config))
        #expect(restored.visibleNowPlayingButtons(isSpokenWord: false, isLiveRadio: false, supportsPlaybackRate: false) == [.songActions, .artist, .album])
        #expect(restored.nowPlayingButtons(isSpokenWord: true) == [.like])
    }

    @Test func switchingPresetsPreservesPinnedCollectionsAndRestoresPresentation() {
        var config = CarPlayLayoutConfiguration()
        let folder = LibraryFolderNodeID(sourceID: "nas", kind: .folder, normalizedRelativePath: "/Music/Live")
        config.pinnedPlaylistIDs = ["commute", "favorites"]
        config.folderIDs = [folder]
        config.sectionOrder.reverse()
        config.opensNowPlayingAfterSelection = false

        config.apply(.focus)
        #expect(config.visibleSections == [.shortcuts])
        #expect(config.opensNowPlayingOnConnect)
        #expect(config.opensNowPlayingAfterSelection)
        #expect(config.minimalNowPlaying)
        #expect(config.pinnedPlaylistIDs == ["commute", "favorites"])
        #expect(config.folderIDs == [folder])
        #expect(config.matchingPreset == .focus)

        config.apply(.artwork)
        #expect(config.browseStyle == .cards)
        #expect(!config.playsCollectionsDirectly)
        #expect(!config.opensNowPlayingOnConnect)
        #expect(!config.minimalNowPlaying)
        config.browseStyle = .covers
        #expect(config.matchingPreset == nil)
    }

    @Test func decodingFutureOptionsKeepsKnownOrderAndUnavailablePins() throws {
        let data = Data(#"{"browseStyle":"future","sectionOrder":["albums","future","albums","shortcuts"],"hiddenSections":["future","playlists"],"pinnedPlaylistIDs":["offline","offline","active"],"opensNowPlayingAfterSelection":false}"#.utf8)
        let config = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: data)
        #expect(config.browseStyle == .list)
        #expect(config.visibleSections == [.albums, .shortcuts, .recentlyAdded])
        #expect(config.pinnedPlaylistIDs == ["offline", "active"])
        #expect(!config.opensNowPlayingAfterSelection)
    }

    @Test func persistenceRoundTripAndCorruptionFallback() throws {
        let suite = "CarPlayLayoutTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var config = CarPlayLayoutConfiguration()
        config.apply(.artwork)
        config.sectionOrder = [.recentlyAdded, .shortcuts, .albums, .playlists]
        config.hiddenSections = []
        config.save(to: defaults)
        #expect(CarPlayLayoutConfiguration.load(from: defaults) == config)
        defaults.set(Data("broken".utf8), forKey: CarPlayLayoutConfiguration.storageKey)
        #expect(CarPlayLayoutConfiguration.load(from: defaults) == .recommended)
    }

    @Test func hiddenSectionsStayHiddenAndShortcutLimitCountsFolders() {
        var config = CarPlayLayoutConfiguration()
        config.hiddenSections = Set(CarPlayHomeSection.allCases)
        #expect(config.visibleSections.isEmpty)
        config.pinnedPlaylistIDs = (0..<11).map(String.init)
        #expect(config.canAddShortcut)
        config.folderIDs = [.init(sourceID: "drive", kind: .folder, normalizedRelativePath: "opaque-id")]
        #expect(!config.canAddShortcut)
    }

    @Test func homeBlockOffersSeeAllOnlyWhenSomethingIsLeftOut() {
        #expect(CarPlayHomeMorePolicy.probeLimit(for: 6) == 7)
        #expect(CarPlayHomeMorePolicy.probeLimit(for: -3) == 1)
        // 取到第 7 个：这一块后面还有。
        #expect(CarPlayHomeMorePolicy.hasMore(fetchedCount: 7, itemLimit: 6, shownCount: 6))
        // 刚好 6 个、全放下了：没有更多。
        #expect(!CarPlayHomeMorePolicy.hasMore(fetchedCount: 6, itemLimit: 6, shownCount: 6))
        #expect(!CarPlayHomeMorePolicy.hasMore(fetchedCount: 3, itemLimit: 6, shownCount: 3))
        // 首页总行数不够，只放下一部分。
        #expect(CarPlayHomeMorePolicy.hasMore(fetchedCount: 5, itemLimit: 6, shownCount: 2))
        #expect(!CarPlayHomeMorePolicy.hasMore(fetchedCount: 0, itemLimit: 6, shownCount: 0))
    }

    /// 五颗都摆满(默认就是满的)时也能直接把一颗换成别的,位置不变;音乐和有声各管各的,
    /// 专注播放下照样能改、存下来,换回标准就出现在车上。
    @Test func fullRowButtonsCanBeReplacedInPlace() throws {
        var config = CarPlayLayoutConfiguration()
        // `#expect` 里不能直接调变更方法:先换,再看结果。
        func replace(_ action: CarPlayNowPlayingAction, _ replacement: CarPlayNowPlayingAction, spoken: Bool = false) -> Bool {
            config.replaceNowPlayingButton(action, with: replacement, isSpokenWord: spoken)
        }
        #expect(config.editableNowPlayingButtons(isSpokenWord: false) == [.shuffle, .repeatMode, .like, .audioQuality, .audioBitRate])
        // 右上角默认是「即将播放」:队列键不在可选里。
        #expect(config.addableNowPlayingButtons(isSpokenWord: false) == [
            .resumeBook, .restart, .songRadio, .addToPlaylist, .suggestLess,
            .audioBadge, .songActions, .album, .artist, .audioFormat, .audioResolution
        ])
        #expect(config.nowPlayingButtonReplacements(for: .audioBitRate, isSpokenWord: false).first == .audioBitRate)
        #expect(config.nowPlayingButtonReplacements(for: .audioBitRate, isSpokenWord: false).dropFirst()
            == config.addableNowPlayingButtons(isSpokenWord: false)[...])

        #expect(replace(.audioBitRate, .audioBadge))
        #expect(config.nowPlayingButtons(isSpokenWord: false) == [.shuffle, .repeatMode, .like, .audioQuality, .audioBadge])
        #expect(config.customSpokenWordButtons == nil)
        #expect(config.visibleNowPlayingButtons(isSpokenWord: false, isLiveRadio: false, supportsPlaybackRate: false)
            == [.shuffle, .repeatMode, .like, .audioQuality, .audioBadge])

        // 换成已经在这一排里的:两颗对调。
        #expect(replace(.shuffle, .like))
        #expect(config.nowPlayingButtons(isSpokenWord: false) == [.like, .repeatMode, .shuffle, .audioQuality, .audioBadge])
        // 换不了的什么也不改:同一颗、不在这一排、清单里没有、右上角占着的队列键。
        let before = config
        #expect(!replace(.like, .like))
        #expect(!replace(.artist, .album))
        #expect(!replace(.like, .playbackRate))
        #expect(!replace(.like, .queue))
        #expect(config == before)
        // 右上角换成别的,队列键就能放进这一排。
        config.topRightAction = .audioInfo
        #expect(config.addableNowPlayingButtons(isSpokenWord: false).contains(.queue))
        #expect(replace(.audioBadge, .queue))
        #expect(config.nowPlayingButtons(isSpokenWord: false).last == .queue)

        // 有声那一排单独存。
        #expect(replace(.slowerPlaybackRate, .like, spoken: true))
        #expect(config.nowPlayingButtons(isSpokenWord: true) == [.skipBackward, .like, .playbackRate, .fasterPlaybackRate, .skipForward])
        #expect(!replace(.like, .artist, spoken: true), "artist is music-only")

        // 专注播放:车上不摆这一排,改动照样存下,换回标准就出现。
        config.apply(.focus)
        #expect(config.visibleNowPlayingButtons(isSpokenWord: false, isLiveRadio: false, supportsPlaybackRate: true).isEmpty)
        #expect(replace(.repeatMode, .album))
        config.minimalNowPlaying = false
        #expect(config.visibleNowPlayingButtons(isSpokenWord: false, isLiveRadio: false, supportsPlaybackRate: true).contains(.album))
        let restored = try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: JSONEncoder().encode(config))
        #expect(restored.nowPlayingButtons(isSpokenWord: false) == config.nowPlayingButtons(isSpokenWord: false))
        #expect(restored.nowPlayingButtons(isSpokenWord: true) == config.nowPlayingButtons(isSpokenWord: true))
    }

    /// 右上角音频信息默认写音质标识加规格(和手机播放页那枚标签一样)。11-30 到 12-03 的测试版把样式存在旧键下,
    /// 那时每次存设置都会把预选的「规格摘要」写进去,分不出是不是自己选的:旧键里的「规格摘要」按新默认,
    /// 自己挑的另外两种照旧;新键里存的什么就是什么。
    @Test func audioInfoStyleDefaultsToBadgeAndKeepsDeliberateChoices() throws {
        func decode(_ json: String) throws -> CarPlayLayoutConfiguration {
            try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: Data(json.utf8))
        }
        #expect(CarPlayLayoutConfiguration().topRightAudioInfoStyle == .badgeAndSpecs)
        #expect(CarPlayLayoutConfiguration.recommended.topRightAudioInfoStyle == .badgeAndSpecs)
        #expect(try decode(#"{"topRightAction":"audioInfo","topRightAudioInfoStyle":"specs"}"#).topRightAudioInfoStyle == .badgeAndSpecs)
        #expect(try decode(#"{"topRightAudioInfoStyle":"badge"}"#).topRightAudioInfoStyle == .badge)
        #expect(try decode(#"{"topRightAudioInfoStyle":"badgeAndSpecs"}"#).topRightAudioInfoStyle == .badgeAndSpecs)
        // 新键优先:换回「规格摘要」以后就一直是它。
        #expect(try decode(#"{"topRightAudioInfoDisplay":"specs","topRightAudioInfoStyle":"badge"}"#).topRightAudioInfoStyle == .specs)
        var chosen = CarPlayLayoutConfiguration()
        chosen.topRightAudioInfoStyle = .specs
        let data = try JSONEncoder().encode(chosen)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["topRightAudioInfoDisplay"] as? String == "specs")
        #expect(object["topRightAudioInfoStyle"] == nil)
        #expect(try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: data).topRightAudioInfoStyle == .specs)
        // 换了默认样式不影响「是不是某个预设」的判断。
        var focus = CarPlayLayoutConfiguration()
        focus.apply(.focus)
        #expect(try JSONDecoder().decode(CarPlayLayoutConfiguration.self, from: JSONEncoder().encode(focus)).matchingPreset == .focus)

        // 设置里选项后面的示例。
        #expect(CarPlayTopRightAudioInfoStyle.specs.example == "FLAC · 24/96 · 2304k")
        #expect(CarPlayTopRightAudioInfoStyle.badge.example == "Hi-Res")
        #expect(CarPlayTopRightAudioInfoStyle.badgeAndSpecs.example == "Hi-Res · 24/96")
        #expect(CarPlayNowPlayingAction.audioBadge.audioInfoExample == "Hi-Res")
        #expect(CarPlayNowPlayingAction.audioQuality.audioInfoExample == "FLAC 24/96")
        #expect(CarPlayNowPlayingAction.audioBitRate.audioInfoExample == "2304 kbps")
        #expect(CarPlayNowPlayingAction.audioResolution.audioInfoExample == "24bit 96kHz")
        #expect(CarPlayNowPlayingAction.audioFormat.audioInfoExample == "FLAC")
        #expect(CarPlayNowPlayingAction.like.audioInfoExample == nil)
    }
}
