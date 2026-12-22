import Foundation

public enum CarPlayLayoutPreset: String, CaseIterable, Identifiable, Sendable {
    case quickPlay, artwork, focus
    public var id: String { rawValue }
    public var titleKey: String { "carplay_preset_" + rawValue }
}

public enum CarPlayBrowseStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case list, covers, cards, capsules
    public var id: String { rawValue }
    public var titleKey: String { "carplay_style_" + rawValue }
}

public enum CarPlayVisualStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case list, wall, capsules
    public var id: String { rawValue }
    public var titleKey: String { "carplay_visual_" + rawValue }
    public var subtitleKey: String { "carplay_visual_" + rawValue + "_detail" }
}

public enum CarPlayHomeSection: String, Codable, CaseIterable, Identifiable, Sendable {
    case shortcuts, playlists, albums, recentlyAdded
    public var id: String { rawValue }
    public var titleKey: String { "carplay_section_" + rawValue }
}

public struct CarPlayMainTab: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case home, library, radio, playlists, songs, albums, artists, folders, search, collection
        /// Books and other spoken word: in progress first, never shuffled.
        case spokenWord
        /// Subscribed podcasts: episodes in progress, the latest ones, then the shows.
        case podcast

        public var titleKey: String {
            switch self {
            case .home: "carplay_home_title"
            case .library: "library_title"
            case .radio: "radio_title"
            case .playlists, .songs, .albums, .artists: "carplay_" + rawValue + "_title"
            case .folders: "library_browse_folder"
            case .search: "search_title"
            case .collection: "carplay_content_sources"
            case .spokenWord: "listening_space_spoken_word"
            case .podcast: "listening_space_podcast"
            }
        }

        public var symbol: String {
            switch self {
            case .home: "house"
            case .library: "square.stack"
            case .radio: "radio"
            case .playlists, .collection: "music.note.list"
            case .songs: "music.note"
            case .albums: "square.stack"
            case .artists: "music.mic"
            case .folders: "folder"
            case .search: "magnifyingglass"
            case .spokenWord: "books.vertical"
            case .podcast: "antenna.radiowaves.left.and.right"
            }
        }
    }

    public var id: String
    public var kind: Kind
    public var title: String
    public var isVisible: Bool
    public var content: CarPlayLayoutItem?

    public init(id: String = UUID().uuidString, kind: Kind, title: String = "", isVisible: Bool = true, content: CarPlayLayoutItem? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.isVisible = isVisible
        self.content = content
    }

    public var symbol: String {
        guard kind == .collection else { return kind.symbol }
        switch content?.kind {
        case .folder: return "folder"
        case .album: return "square.stack"
        default: return "music.note.list"
        }
    }

    public var isValid: Bool {
        guard !id.isEmpty else { return false }
        guard kind == .collection else { return true }
        guard let content, !content.targetID.isEmpty else { return false }
        return content.kind == .playlist || content.kind == .album || (content.kind == .folder && content.folderID != nil)
    }

    public static var defaults: [Self] {
        [Kind.home, .library, .radio, .playlists].map { Self(id: "tab." + $0.rawValue, kind: $0) }
    }
}

public enum CarPlaySiriPresentation: String, Codable, Sendable {
    case button, row
}

public enum CarPlayLyricsPosition: String, Codable, CaseIterable, Identifiable, Sendable {
    case followPhone, off, subtitle, title
    public var id: String { rawValue }
    public var titleKey: String { "carplay_lyrics_" + rawValue }

    public func isEnabled(phoneEnabled: Bool) -> Bool {
        switch self {
        case .followPhone: phoneEnabled
        case .off: false
        case .subtitle, .title: true
        }
    }
}

public enum CarPlayTopRightAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case queue, album, audioInfo, more, hidden
    public var id: String { rawValue }
    public var titleKey: String {
        switch self {
        case .queue: "carplay_up_next"
        case .more: "more"
        default: "carplay_top_" + rawValue
        }
    }
}

public enum CarPlayTopRightAudioInfoStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case specs, badge, badgeAndSpecs
    public var id: String { rawValue }
    public var titleKey: String {
        switch self {
        case .specs: "carplay_audio_summary"
        case .badge: "carplay_audio_badge"
        case .badgeAndSpecs: "carplay_audio_badge_and_specs"
        }
    }
}

extension CarPlayTopRightAudioInfoStyle {
    /// 设置里给每种样式配的示例:一首 24bit/96kHz 的 FLAC 在车上右上角会写成什么。
    public var example: String {
        CarPlayAudioQualityText(song: CarPlayAudioInfoExample.song, transcodePlan: .original).topRightTitle(style: self)
    }
}

extension CarPlayNowPlayingAction {
    /// 音频信息类按钮在车上写什么的示例(同一首 24bit/96kHz 的 FLAC);别的按钮没有。
    public var audioInfoExample: String? {
        guard isAudioInfo else { return nil }
        let quality = CarPlayAudioQualityText(song: CarPlayAudioInfoExample.song, transcodePlan: .original)
        if self == .audioBadge { return quality.tierLabel }
        return quality.lines(for: self).joined(separator: " ")
    }
}

/// 设置里音频信息类选项的示例用的那首歌。
enum CarPlayAudioInfoExample {
    static let song = Song(id: "carplay-audio-info-example", title: "", fileFormat: .flac, filePath: "example.flac",
                           sourceID: "example", bitRate: 2_304, sampleRate: 96_000, bitDepth: 24)
}

public enum CarPlayNowPlayingAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case shuffle, repeatMode, like, audioQuality, queue, album, playbackRate, skipBackward, skipForward
    case audioBadge, audioFormat, audioBitRate, audioResolution, songActions, artist
    /// 有声内容的减一档、加一档(#423),和中间那颗速度键排成 Apple Books 那样的「− 1.25× +」。
    case slowerPlaybackRate, fasterPlaybackRate
    case resumeMusic, resumeBook, restart, songRadio, addToPlaylist, suggestLess
    case bookmark, chapters, restartChapter, sleepAfterChapter, voiceBoost, smartSpeed
    case markPlayed, skipEpisode, podcastShows, favoriteStation, stationList, lastStation

    public var isAudioInfo: Bool {
        [.audioQuality, .audioBadge, .audioFormat, .audioBitRate, .audioResolution].contains(self)
    }

    /// 调速度的三颗键:当前内容不能变速时一起不出现。
    public var isPlaybackRateControl: Bool {
        [.playbackRate, .slowerPlaybackRate, .fasterPlaybackRate].contains(self)
    }

    public var id: String { rawValue }
    public var titleKey: String {
        switch self {
        case .resumeMusic: "carplay_resume_music"
        case .resumeBook: "intent_continue_book_title"
        case .restart: "carplay_restart"
        case .songRadio: "start_song_radio"
        case .addToPlaylist: "add_to_playlist"
        case .suggestLess: "carplay_suggest_less"
        case .bookmark: "spoken_word_add_bookmark"
        case .chapters: "chapters_title"
        case .restartChapter: "carplay_restart_chapter"
        case .sleepAfterChapter: "sleep_at_chapter_end"
        case .voiceBoost: "spoken_word_voice_boost"
        case .smartSpeed: "spoken_word_smart_speed"
        case .markPlayed: "podcast_mark_played"
        case .skipEpisode: "carplay_skip_episode"
        case .podcastShows: "home_section_podcasts"
        case .favoriteStation: "carplay_favorite_station"
        case .stationList: "carplay_station_list"
        case .lastStation: "carplay_last_station"
        case .shuffle: "shuffle"
        case .repeatMode: "repeat"
        case .like: "player_controls_action_like"
        case .audioQuality: "carplay_audio_summary"
        case .audioBadge: "carplay_audio_badge"
        case .audioFormat: "format_label"
        case .audioBitRate: "songs_column_bitrate"
        case .audioResolution: "carplay_audio_resolution"
        case .queue: "carplay_up_next"
        case .album: "carplay_albums_title"
        case .artist: "go_to_artist"
        case .songActions: "carplay_song_actions"
        case .playbackRate: "playback_rate"
        case .slowerPlaybackRate: "transcript_reader_speed_slower"
        case .fasterPlaybackRate: "transcript_reader_speed_faster"
        case .skipBackward: "spoken_word_skip_backward"
        case .skipForward: "spoken_word_skip_forward"
        }
    }
    public var symbol: String {
        switch self {
        case .resumeMusic: "music.note"
        case .resumeBook: "books.vertical"
        case .restart: "backward.end"
        case .songRadio: "dot.radiowaves.left.and.right"
        case .addToPlaylist: "text.badge.plus"
        case .suggestLess: "hand.thumbsdown"
        case .bookmark: "bookmark"
        case .chapters: "list.number"
        case .restartChapter: "backward.end"
        case .sleepAfterChapter: "moon"
        case .voiceBoost: "waveform"
        case .smartSpeed: "gauge.with.dots.needle.67percent"
        case .markPlayed: "checkmark.circle"
        case .skipEpisode: "forward.end"
        case .podcastShows: "antenna.radiowaves.left.and.right"
        case .favoriteStation: "star"
        case .stationList: "list.bullet"
        case .lastStation: "arrow.uturn.backward.circle"
        case .shuffle: "shuffle"
        case .repeatMode: "repeat"
        case .like: "heart"
        case .audioBadge: NowPlayingAudioTagBadgePolicy.symbolName(for: .hiRes, isTranscoded: false)
        case .audioQuality, .audioFormat, .audioBitRate, .audioResolution: "waveform"
        case .queue: "list.bullet"
        case .album: "square.stack"
        case .artist: "music.mic"
        case .songActions: "ellipsis.circle"
        case .playbackRate: "speedometer"
        case .slowerPlaybackRate: "minus.circle"
        case .fasterPlaybackRate: "plus.circle"
        case .skipBackward: "gobackward"
        case .skipForward: "goforward"
        }
    }

    /// 前五个就是默认按钮。有声内容默认「快退 − 速度 + 快进」(#423):听书时系统那两个切换键
    /// 默认是上一章、下一章,车上最常用的快退快进和调速度都放在这一排;喜欢、音质留在可选列表里。
    public static func available(isSpokenWord: Bool) -> [Self] {
        available(for: isSpokenWord ? .spokenWord : .music)
    }

    public static func available(for space: ListeningSpace) -> [Self] {
        let spoken: [Self] = [.skipBackward, .slowerPlaybackRate, .playbackRate, .fasterPlaybackRate, .skipForward]
        let info: [Self] = [.audioQuality, .audioBadge, .queue, .audioFormat, .audioBitRate, .audioResolution]
        switch space {
        case .music, .ambient:
            return [.shuffle, .repeatMode, .like, .audioQuality, .audioBitRate, .resumeBook, .restart,
                    .songRadio, .addToPlaylist, .suggestLess, .audioBadge, .queue, .songActions, .album, .artist,
                    .audioFormat, .audioResolution]
        case .spokenWord:
            return spoken + [.resumeMusic, .bookmark, .chapters, .restartChapter, .sleepAfterChapter,
                              .voiceBoost, .smartSpeed, .like] + info
        case .podcast:
            return [.markPlayed, .slowerPlaybackRate, .playbackRate, .fasterPlaybackRate, .skipEpisode,
                    .like, .podcastShows, .voiceBoost, .smartSpeed, .skipBackward, .skipForward] + info
        case .radio:
            return [.favoriteStation, .stationList, .lastStation, .voiceBoost]
        }
    }

    public static func defaults(isSpokenWord: Bool) -> [Self] {
        Array(available(isSpokenWord: isSpokenWord).prefix(CarPlayLayoutConfiguration.maximumNowPlayingButtonCount))
    }
}

/// 每一侧未指定时跟随手机锁屏，包括之后在手机上改的跳转秒数。
public struct CarPlayTransportButtons: Codable, Equatable, Sendable {
    public var backward: NowPlayingSkipControlsPolicy.Action?
    public var forward: NowPlayingSkipControlsPolicy.Action?

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func button(_ key: CodingKeys) -> NowPlayingSkipControlsPolicy.Action? {
            guard let action = try? values.decode(NowPlayingSkipControlsPolicy.Action.self, forKey: key) else { return nil }
            if let seconds = action.skipSeconds, !SpokenWordSkipPolicy.allowedIntervals.contains(seconds) { return nil }
            return action
        }
        backward = button(.backward)
        forward = button(.forward)
    }
}

public struct CarPlayLayoutConfiguration: Codable, Equatable, Sendable {
    public static let storageKey = "primuse.carplay.layout.v1"
    public static let maximumShortcutCount = 12
    public static let maximumBlockCount = 12
    public static let maximumSavedTabCount = 12
    public static let maximumNowPlayingButtonCount = 5

    public var browseStyle: CarPlayBrowseStyle = .list
    public var sectionOrder: [CarPlayHomeSection] = CarPlayHomeSection.allCases
    public var hiddenSections: Set<CarPlayHomeSection> = [.albums]
    public var playsCollectionsDirectly = true
    public var opensNowPlayingOnConnect = false
    public var opensNowPlayingAfterSelection = true
    public var minimalNowPlaying = false
    public var lyricsPosition: CarPlayLyricsPosition = .followPhone
    public var topRightAction: CarPlayTopRightAction = .queue
    /// 右上角选了「音频信息」时写什么。默认「音质与规格」(Hi-Res · 24/96、无损 · 16/44.1、MP3 · 320k),
    /// 和手机播放页进度条下那枚音质标签一样;存在 `topRightAudioInfoDisplay` 键下,旧键见 `init(from:)`。
    public var topRightAudioInfoStyle: CarPlayTopRightAudioInfoStyle = .badgeAndSpecs
    public var customNowPlayingButtons: [CarPlayNowPlayingAction]?
    public var customSpokenWordButtons: [CarPlayNowPlayingAction]?
    public var customPodcastButtons: [CarPlayNowPlayingAction]?
    public var customRadioButtons: [CarPlayNowPlayingAction]?
    public var quickPlaylistID: String?
    public var shortcutOrder = Self.shortcutSpaces
    public var hiddenShortcutSpaces = Set<ListeningSpace>()
    public static let shortcutSpaces: [ListeningSpace] = [.music, .spokenWord, .podcast, .radio]
    public var podcastTransport: CarPlayTransportButtons = {
        var pair = CarPlayTransportButtons()
        pair.backward = .skip(15)
        pair.forward = .skip(30)
        return pair
    }()
    public var musicTransport = CarPlayTransportButtons()
    public var audiobookTransport = CarPlayTransportButtons()
    public var pinnedPlaylistIDs: [String] = []
    public var pinnedFolders = "[]"
    public var customBlocks: [CarPlayLayoutBlock]?
    public var visualStyle: CarPlayVisualStyle = .list
    public var customTabs: [CarPlayMainTab]?
    public var siriPresentation: CarPlaySiriPresentation = .button

    public init() {}

    public static var recommended: Self {
        var configuration = Self()
        configuration.visualStyle = .wall
        configuration.browseStyle = .covers
        configuration.blocks = [CarPlayLayoutBlockKind.shortcuts, .recentlyPlayed, .forYou, .playlists].map { kind in
            var block = CarPlayLayoutBlock(id: "recommended." + kind.rawValue, kind: kind,
                                          style: kind == .shortcuts ? .list : .covers)
            block.columns = 2
            block.itemLimit = kind == .shortcuts ? 5 : 6
            return block
        }
        return configuration
    }

    public func nowPlayingButtons(isSpokenWord: Bool) -> [CarPlayNowPlayingAction] {
        nowPlayingButtons(for: isSpokenWord ? .spokenWord : .music)
    }

    public func nowPlayingButtons(for space: ListeningSpace) -> [CarPlayNowPlayingAction] {
        let saved: [CarPlayNowPlayingAction]?
        switch space {
        case .music, .ambient: saved = customNowPlayingButtons
        case .spokenWord: saved = customSpokenWordButtons
        case .podcast: saved = customPodcastButtons
        case .radio: saved = customRadioButtons
        }
        let available = CarPlayNowPlayingAction.available(for: space)
        return Array(Self.unique(saved ?? available).filter(available.contains).prefix(Self.maximumNowPlayingButtonCount))
    }

    public mutating func setNowPlayingButtons(_ buttons: [CarPlayNowPlayingAction], isSpokenWord: Bool) {
        setNowPlayingButtons(buttons, for: isSpokenWord ? .spokenWord : .music)
    }

    public mutating func setNowPlayingButtons(_ buttons: [CarPlayNowPlayingAction], for space: ListeningSpace) {
        switch space {
        case .music, .ambient: customNowPlayingButtons = buttons
        case .spokenWord: customSpokenWordButtons = buttons
        case .podcast: customPodcastButtons = buttons
        case .radio: customRadioButtons = buttons
        }
    }

    public func visibleNowPlayingButtons(isSpokenWord: Bool, isLiveRadio: Bool, supportsPlaybackRate: Bool) -> [CarPlayNowPlayingAction] {
        let space: ListeningSpace = isLiveRadio ? .radio : (isSpokenWord ? .spokenWord : .music)
        return visibleNowPlayingButtons(for: space, supportsPlaybackRate: supportsPlaybackRate)
    }

    public func visibleNowPlayingButtons(for space: ListeningSpace, supportsPlaybackRate: Bool) -> [CarPlayNowPlayingAction] {
        guard !minimalNowPlaying else { return [] }
        return editableNowPlayingButtons(for: space).filter { !$0.isPlaybackRateControl || supportsPlaybackRate }
    }

    public var folderIDs: [LibraryFolderNodeID] {
        get { HomeFolderPinStorage.decode(pinnedFolders) }
        set { pinnedFolders = HomeFolderPinStorage.encode(newValue) }
    }

    public var canAddShortcut: Bool {
        pinnedPlaylistIDs.count + folderIDs.count < Self.maximumShortcutCount
    }

    public var showsSiri: Bool { blocks.first { $0.kind == .siri }?.isVisible ?? false }

    public var tabs: [CarPlayMainTab] {
        get {
            var seen = Set<String>()
            let valid = (customTabs ?? CarPlayMainTab.defaults).filter { $0.isValid && seen.insert($0.id).inserted }
            return Array(valid.prefix(Self.maximumSavedTabCount))
        }
        set { customTabs = newValue }
    }

    public func visibleTabs(maximumCount: Int) -> [CarPlayMainTab] {
        let visible = tabs.filter(\.isVisible)
        return Array((visible.isEmpty ? [CarPlayMainTab.defaults[0]] : visible).prefix(max(1, maximumCount)))
    }

    @discardableResult
    public mutating func setTabVisible(_ id: String, visible: Bool, maximumCount: Int) -> Bool {
        var updated = tabs
        guard let index = updated.firstIndex(where: { $0.id == id }) else { return false }
        guard updated[index].isVisible != visible else { return true }
        let count = updated.filter(\.isVisible).count
        guard visible ? count < maximumCount : count > 1 else { return false }
        updated[index].isVisible = visible
        tabs = updated
        return true
    }

    @discardableResult
    public mutating func moveTab(_ id: String, before destination: String?) -> Bool {
        var updated = tabs
        guard id != destination, let index = updated.firstIndex(where: { $0.id == id }),
              destination == nil || updated.contains(where: { $0.id == destination }) else { return false }
        let tab = updated.remove(at: index)
        let target = destination.flatMap { id in updated.firstIndex { $0.id == id } } ?? updated.count
        updated.insert(tab, at: target)
        tabs = updated
        return true
    }

    public var visibleSections: [CarPlayHomeSection] {
        Self.unique(sectionOrder + CarPlayHomeSection.allCases).filter { !hiddenSections.contains($0) }
    }

    public var blocks: [CarPlayLayoutBlock] {
        get {
            if let customBlocks {
                var seen = Set<String>()
                return Array(customBlocks.filter { seen.insert($0.id).inserted }.prefix(Self.maximumBlockCount)).map(\.normalized)
            }
            return visibleSections.map { section in
                var block = CarPlayLayoutBlock(id: "legacy." + section.rawValue,
                                               kind: CarPlayLayoutBlockKind(rawValue: section.rawValue) ?? .custom,
                                               style: browseStyle)
                block.playsImmediately = section == .shortcuts || playsCollectionsDirectly
                block.itemLimit = section == .shortcuts ? 24 : (section == .recentlyAdded ? 8 : 6)
                return block
            }
        }
        set { customBlocks = newValue.map(\.normalized) }
    }

    @discardableResult
    public mutating func moveBlock(_ id: String, before destination: String?) -> Bool {
        guard id != destination else { return false }
        var updated = blocks
        guard let index = updated.firstIndex(where: { $0.id == id }),
              destination == nil || updated.contains(where: { $0.id == destination }) else { return false }
        let block = updated.remove(at: index)
        let target = destination.flatMap { destination in updated.firstIndex { $0.id == destination } } ?? updated.count
        updated.insert(block, at: target)
        blocks = updated
        return true
    }

    @discardableResult
    public mutating func moveItem(_ id: String, from sourceID: String, to destinationID: String, before itemID: String? = nil) -> Bool {
        guard id != itemID else { return false }
        var updated = blocks
        guard let source = updated.firstIndex(where: { $0.id == sourceID }),
              let destination = updated.firstIndex(where: { $0.id == destinationID }),
              (updated[destination].kind == .custom || updated[destination].usesCustomContent),
              source == destination || (updated[destination].items.count < 60 && !updated[destination].items.contains { $0.id == id }),
              let index = updated[source].items.firstIndex(where: { $0.id == id }),
              itemID == nil || updated[destination].items.contains(where: { $0.id == itemID }) else { return false }
        let item = updated[source].items.remove(at: index)
        let target = itemID.flatMap { id in updated[destination].items.firstIndex { $0.id == id } }
            ?? updated[destination].items.count
        updated[destination].items.insert(item, at: target)
        updated[destination].itemLimit = max(updated[destination].itemLimit, updated[destination].items.count)
        blocks = updated
        return true
    }

    public mutating func apply(_ preset: CarPlayLayoutPreset) {
        let playlists = pinnedPlaylistIDs
        let folders = pinnedFolders
        let collections = blocks.filter { $0.kind == .custom || $0.usesCustomContent }
        let tabs = customTabs
        let siri = siriPresentation
        let musicButtons = customNowPlayingButtons
        let spokenButtons = customSpokenWordButtons
        let transport = (musicTransport, audiobookTransport, podcastTransport)
        let extra = (customPodcastButtons, customRadioButtons, quickPlaylistID, shortcutOrder, hiddenShortcutSpaces)
        self = Self()
        customTabs = tabs
        siriPresentation = siri
        customNowPlayingButtons = musicButtons
        customSpokenWordButtons = spokenButtons
        (musicTransport, audiobookTransport, podcastTransport) = transport
        (customPodcastButtons, customRadioButtons, quickPlaylistID, shortcutOrder, hiddenShortcutSpaces) = extra
        pinnedPlaylistIDs = playlists
        pinnedFolders = folders
        switch preset {
        case .quickPlay:
            break
        case .artwork:
            visualStyle = .wall
            browseStyle = .cards
            hiddenSections = []
            playsCollectionsDirectly = false
        case .focus:
            hiddenSections = [.playlists, .albums, .recentlyAdded]
            opensNowPlayingOnConnect = true
            minimalNowPlaying = true
        }
        if !collections.isEmpty {
            blocks = collections.map { block in
                var updated = block
                updated.style = browseStyle
                return updated
            } + blocks
        }
    }

    public mutating func applyVisualStyle(_ style: CarPlayVisualStyle) {
        visualStyle = style
        browseStyle = style == .list ? .list : (style == .capsules ? .capsules : .covers)
        blocks = blocks.map { block in
            var result = block
            result.style = browseStyle
            result.columns = style == .wall ? 3 : 2
            result.rowsPerPage = style == .capsules ? 3 : 2
            return result
        }
    }

    public var matchingPreset: CarPlayLayoutPreset? {
        var presentation = self
        presentation.pinnedPlaylistIDs = []
        presentation.pinnedFolders = "[]"
        presentation.customTabs = nil
        presentation.siriPresentation = .button
        presentation.customNowPlayingButtons = nil
        presentation.customSpokenWordButtons = nil
        presentation.customPodcastButtons = nil
        presentation.customRadioButtons = nil
        presentation.quickPlaylistID = nil
        presentation.shortcutOrder = Self.shortcutSpaces
        presentation.hiddenShortcutSpaces = []
        presentation.podcastTransport = Self().podcastTransport
        presentation.musicTransport = CarPlayTransportButtons()
        presentation.audiobookTransport = CarPlayTransportButtons()
        return CarPlayLayoutPreset.allCases.first { preset in
            var candidate = Self()
            candidate.apply(preset)
            return candidate == presentation
        }
    }

    public static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: storageKey),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return .recommended }
        return value
    }

    public func save(to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    private enum CodingKeys: String, CodingKey {
        case browseStyle, sectionOrder, hiddenSections, playsCollectionsDirectly
        case opensNowPlayingOnConnect, opensNowPlayingAfterSelection, minimalNowPlaying
        case customNowPlayingButtons, customSpokenWordButtons
        case musicTransport, audiobookTransport, podcastTransport
        case customPodcastButtons, customRadioButtons, quickPlaylistID, shortcutOrder, hiddenShortcutSpaces
        case lyricsPosition, topRightAction
        case topRightAudioInfoStyle = "topRightAudioInfoDisplay"
        case pinnedPlaylistIDs, pinnedFolders, customBlocks, visualStyle, customTabs, siriPresentation
    }

    /// 11-30 到 12-03 的测试版把右上角样式存在这个键下。
    private enum LegacyCodingKeys: String, CodingKey {
        case topRightAudioInfoStyle
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        browseStyle = (try? values.decode(CarPlayBrowseStyle.self, forKey: .browseStyle)) ?? browseStyle
        visualStyle = (try? values.decode(CarPlayVisualStyle.self, forKey: .visualStyle)) ?? (browseStyle == .list ? .list : .wall)
        if (try? values.decode(String.self, forKey: .visualStyle)) == "split" {
            visualStyle = .list
            browseStyle = .list
        }
        siriPresentation = (try? values.decode(CarPlaySiriPresentation.self, forKey: .siriPresentation)) ?? .button
        if let records = try? values.decode([TabRecord].self, forKey: .customTabs) {
            customTabs = records.compactMap(\.value)
        }
        if let order = try? values.decode([String].self, forKey: .sectionOrder) {
            sectionOrder = Self.unique(order.compactMap(CarPlayHomeSection.init(rawValue:)) + CarPlayHomeSection.allCases)
        }
        if let hidden = try? values.decode([String].self, forKey: .hiddenSections) {
            hiddenSections = Set(hidden.compactMap(CarPlayHomeSection.init(rawValue:)))
        }
        playsCollectionsDirectly = (try? values.decode(Bool.self, forKey: .playsCollectionsDirectly)) ?? playsCollectionsDirectly
        opensNowPlayingOnConnect = (try? values.decode(Bool.self, forKey: .opensNowPlayingOnConnect)) ?? opensNowPlayingOnConnect
        opensNowPlayingAfterSelection = (try? values.decode(Bool.self, forKey: .opensNowPlayingAfterSelection)) ?? opensNowPlayingAfterSelection
        minimalNowPlaying = (try? values.decode(Bool.self, forKey: .minimalNowPlaying)) ?? minimalNowPlaying
        lyricsPosition = (try? values.decode(CarPlayLyricsPosition.self, forKey: .lyricsPosition)) ?? lyricsPosition
        topRightAction = (try? values.decode(CarPlayTopRightAction.self, forKey: .topRightAction)) ?? topRightAction
        if let style = try? values.decode(CarPlayTopRightAudioInfoStyle.self, forKey: .topRightAudioInfoStyle) {
            topRightAudioInfoStyle = style
        } else if let legacy = try? decoder.container(keyedBy: LegacyCodingKeys.self)
            .decode(CarPlayTopRightAudioInfoStyle.self, forKey: .topRightAudioInfoStyle), legacy != .specs {
            // 旧键里的「规格摘要」是当时预选的默认值(每次存设置都会写进去),分不出是不是自己选的,
            // 按新的默认显示音质标识;另外两种只能是自己挑的,照旧。
            topRightAudioInfoStyle = legacy
        }
        if let actions = try? values.decode([String].self, forKey: .customNowPlayingButtons) {
            customNowPlayingButtons = actions.compactMap(CarPlayNowPlayingAction.init(rawValue:))
        }
        if let actions = try? values.decode([String].self, forKey: .customSpokenWordButtons) {
            customSpokenWordButtons = actions.compactMap(CarPlayNowPlayingAction.init(rawValue:))
        }
        for (key, space) in [(CodingKeys.customPodcastButtons, ListeningSpace.podcast), (.customRadioButtons, .radio)] {
            if let saved = try? values.decode([String].self, forKey: key) {
                setNowPlayingButtons(saved.compactMap(CarPlayNowPlayingAction.init(rawValue:)), for: space)
            }
        }
        // 旧版播客与书共用一排，迁移时复制一次，此后独立调整。
        if !values.contains(.podcastTransport), customPodcastButtons == nil { customPodcastButtons = customSpokenWordButtons }
        quickPlaylistID = try? values.decode(String.self, forKey: .quickPlaylistID)
        func spaces(_ key: CodingKeys) -> [ListeningSpace] {
            ((try? values.decode([String].self, forKey: key)) ?? []).compactMap(ListeningSpace.init(rawValue:))
                .filter(Self.shortcutSpaces.contains)
        }
        shortcutOrder = Self.unique(spaces(.shortcutOrder) + Self.shortcutSpaces)
        hiddenShortcutSpaces = Set(spaces(.hiddenShortcutSpaces))
        podcastTransport = (try? values.decode(CarPlayTransportButtons.self, forKey: .podcastTransport)) ?? podcastTransport
        if podcastTransport.backward == .chapter { podcastTransport.backward = nil }
        if podcastTransport.forward == .chapter { podcastTransport.forward = nil }
        musicTransport = (try? values.decode(CarPlayTransportButtons.self, forKey: .musicTransport)) ?? musicTransport
        if musicTransport.backward == .chapter { musicTransport.backward = nil }
        if musicTransport.forward == .chapter { musicTransport.forward = nil }
        audiobookTransport = (try? values.decode(CarPlayTransportButtons.self, forKey: .audiobookTransport)) ?? audiobookTransport
        pinnedPlaylistIDs = Self.unique((try? values.decode([String].self, forKey: .pinnedPlaylistIDs)) ?? [])
        pinnedFolders = (try? values.decode(String.self, forKey: .pinnedFolders)) ?? pinnedFolders
        if let records = try? values.decode([BlockRecord].self, forKey: .customBlocks) {
            customBlocks = records.compactMap(\.value)
        }
    }

    private struct BlockRecord: Decodable {
        let value: CarPlayLayoutBlock?
        init(from decoder: Decoder) throws { value = try? CarPlayLayoutBlock(from: decoder) }
    }

    private struct TabRecord: Decodable {
        let value: CarPlayMainTab?
        init(from decoder: Decoder) throws { value = try? CarPlayMainTab(from: decoder) }
    }

    private static func unique<T: Hashable>(_ values: [T]) -> [T] {
        var seen = Set<T>()
        return values.filter { seen.insert($0).inserted }
    }
}

// MARK: - 手机上改「最下面那一排」

extension CarPlayLayoutConfiguration {
    /// 编辑器里列的那一排:存下的(没存过就是默认那五个);右上角已经是「即将播放」时不列队列键,车上也不摆它。
    public func editableNowPlayingButtons(isSpokenWord: Bool) -> [CarPlayNowPlayingAction] {
        editableNowPlayingButtons(for: isSpokenWord ? .spokenWord : .music)
    }

    public func editableNowPlayingButtons(for space: ListeningSpace) -> [CarPlayNowPlayingAction] {
        nowPlayingButtons(for: space).filter { $0 != .queue || topRightAction != .queue }
    }

    /// 还能放进这一排的:同一份可选清单里没摆上的,右上角占着的队列键除外。
    public func addableNowPlayingButtons(isSpokenWord: Bool) -> [CarPlayNowPlayingAction] {
        addableNowPlayingButtons(for: isSpokenWord ? .spokenWord : .music)
    }

    public func addableNowPlayingButtons(for space: ListeningSpace) -> [CarPlayNowPlayingAction] {
        let current = editableNowPlayingButtons(for: space)
        return CarPlayNowPlayingAction.available(for: space).filter {
            !current.contains($0) && ($0 != .queue || topRightAction != .queue)
        }
    }

    /// 点一颗键时列出的选择:它自己在最前(打勾),后面是还能放进来的。五颗都摆满时也能直接换,不必先删一颗。
    public func nowPlayingButtonReplacements(for action: CarPlayNowPlayingAction, isSpokenWord: Bool) -> [CarPlayNowPlayingAction] {
        nowPlayingButtonReplacements(for: action, in: isSpokenWord ? .spokenWord : .music)
    }

    public func nowPlayingButtonReplacements(for action: CarPlayNowPlayingAction, in space: ListeningSpace) -> [CarPlayNowPlayingAction] {
        [action] + addableNowPlayingButtons(for: space)
    }

    /// 把一颗键原地换成另一颗,位置不变;新键已经在这一排里时两颗对调。换不了(同一颗、不在这一排、
    /// 这份清单里没有、或是右上角占着的队列键)返回 false,什么也不改。
    @discardableResult
    public mutating func replaceNowPlayingButton(
        _ action: CarPlayNowPlayingAction, with replacement: CarPlayNowPlayingAction, isSpokenWord: Bool
    ) -> Bool {
        replaceNowPlayingButton(action, with: replacement, in: isSpokenWord ? .spokenWord : .music)
    }

    @discardableResult
    public mutating func replaceNowPlayingButton(
        _ action: CarPlayNowPlayingAction, with replacement: CarPlayNowPlayingAction, in space: ListeningSpace
    ) -> Bool {
        var buttons = editableNowPlayingButtons(for: space)
        guard action != replacement, let index = buttons.firstIndex(of: action),
              CarPlayNowPlayingAction.available(for: space).contains(replacement),
              replacement != .queue || topRightAction != .queue else { return false }
        if let other = buttons.firstIndex(of: replacement) {
            buttons.swapAt(index, other)
        } else {
            buttons[index] = replacement
        }
        setNowPlayingButtons(buttons, for: space)
        return true
    }
}

/// 车机音频信息的操作都在播放页上方完成，只有选中专辑或艺人才离开播放页。
public enum CarPlayAudioQualityPopupPolicy {
    public struct Labels: Sendable, Equatable {
        public let original: String
        public let kbps320: String
        public let kbps256: String
        public let kbps192: String
        public let kbps128: String
        public let ok: String
        public let originalFilePrefix: String
        public let outputPrefix: String
        public let fallbackTitle: String
        public let goToAlbum: String
        public let goToArtist: String
        public let streamingQuality: String
        public let albumAndArtist: String
        public let cancel: String

        public init(
            original: String,
            kbps320: String,
            kbps256: String,
            kbps192: String,
            kbps128: String,
            ok: String,
            originalFilePrefix: String,
            outputPrefix: String,
            fallbackTitle: String,
            goToAlbum: String,
            goToArtist: String,
            streamingQuality: String,
            albumAndArtist: String,
            cancel: String
        ) {
            self.original = original
            self.kbps320 = kbps320
            self.kbps256 = kbps256
            self.kbps192 = kbps192
            self.kbps128 = kbps128
            self.ok = ok
            self.originalFilePrefix = originalFilePrefix
            self.outputPrefix = outputPrefix
            self.fallbackTitle = fallbackTitle
            self.goToAlbum = goToAlbum
            self.goToArtist = goToArtist
            self.streamingQuality = streamingQuality
            self.albumAndArtist = albumAndArtist
            self.cancel = cancel
        }

        public func title(for preference: StreamQualityPreference) -> String {
            switch preference {
            case .original: original
            case .kbps320: kbps320
            case .kbps256: kbps256
            case .kbps192: kbps192
            case .kbps128: kbps128
            }
        }
    }

    public enum ActionKind: Sendable, Equatable {
        case submenu(Presentation)
        case selectQuality(StreamQualityPreference)
        case dismiss
        case goToAlbum
        case goToArtist
    }

    public enum Layout: Sendable, Equatable {
        case alert
        case actionSheet
    }

    /// 当前这首能去哪儿:和点下去走的是同一次读取(车机那边是 `CarPlayNowPlayingNavigationCache.targets`)。
    public struct Navigation: Sendable, Equatable {
        public let hasAlbum: Bool
        public let hasArtist: Bool

        public init(hasAlbum: Bool, hasArtist: Bool) {
            self.hasAlbum = hasAlbum
            self.hasArtist = hasArtist
        }

        public static let none = Self(hasAlbum: false, hasArtist: false)
    }

    public struct Action: Sendable, Equatable {
        public let title: String
        public let kind: ActionKind
        public let isSelected: Bool
        public var isCancelStyle: Bool { kind == .dismiss }

        init(title: String, kind: ActionKind, isSelected: Bool = false) {
            self.title = title
            self.kind = kind
            self.isSelected = isSelected
        }
    }

    public struct Presentation: Sendable, Equatable {
        public let titleVariants: [String]
        public let actions: [Action]
        public let layout: Layout
    }

    public static func presentation(
        quality: CarPlayAudioQualityText,
        outputSampleRateText: String?,
        supportsBitrateSwitching: Bool,
        activePreference: StreamQualityPreference,
        maximumActionCount: Int,
        navigation: Navigation = .none,
        labels: Labels
    ) -> Presentation {
        let titles = titleVariants(
            quality: quality,
            outputSampleRateText: outputSampleRateText,
            labels: labels
        )
        // 音频应用的警告框可能只允许一个键，操作表可放两个选择和一个取消键。
        let alertLimit = max(1, maximumActionCount)
        func popup(_ actions: [Action]) -> Presentation {
            Presentation(titleVariants: titles, actions: actions,
                         layout: actions.count <= alertLimit ? .alert : .actionSheet)
        }
        var destinations: [Action] = []
        if navigation.hasAlbum {
            destinations.append(Action(title: labels.goToAlbum, kind: .goToAlbum))
        }
        if navigation.hasArtist {
            destinations.append(Action(title: labels.goToArtist, kind: .goToArtist))
        }
        guard supportsBitrateSwitching else {
            return popup(destinations + [Action(title: labels.ok, kind: .dismiss)])
        }

        let cancel = Action(title: labels.cancel, kind: .dismiss)
        let presets = StreamQualityPreference.allCases.map { preference in
            let title = labels.title(for: preference)
            return preference == activePreference
                ? Action(title: "✓ \(title)", kind: .dismiss, isSelected: true)
                : Action(title: title, kind: .selectQuality(preference))
        }
        if presets.count + destinations.count <= alertLimit {
            return popup(presets + destinations)
        }

        // 当前档兼作关闭键，另外四档两两分组，组名直接列出可选的档位。
        let quality: Presentation
        if presets.count <= alertLimit {
            quality = popup(presets)
        } else {
            let alternatives = presets.filter { !$0.isSelected }
            func group(_ choices: ArraySlice<Action>) -> Action {
                let title = choices.map(\.title).joined(separator: " / ")
                return Action(title: title, kind: .submenu(popup(choices + [cancel])))
            }
            quality = popup([group(alternatives.prefix(2)), group(alternatives.dropFirst(2))]
                            + presets.filter(\.isSelected))
        }
        guard let first = destinations.first else { return quality }
        let destination = destinations.count == 1 ? first
            : Action(title: labels.albumAndArtist, kind: .submenu(popup(destinations + [cancel])))
        return popup([Action(title: labels.streamingQuality, kind: .submenu(quality)), destination, cancel])
    }

    private static func titleVariants(
        quality: CarPlayAudioQualityText,
        outputSampleRateText: String?,
        labels: Labels
    ) -> [String] {
        let details = quality.details.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = quality.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceDetails = quality.sourceDetails?.trimmingCharacters(in: .whitespacesAndNewlines)
        let output = outputSampleRateText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let primary = details.isEmpty ? summary : details

        var candidates: [String] = []
        if let sourceDetails, !sourceDetails.isEmpty {
            if let output, !output.isEmpty {
                candidates.append("\(primary) · \(labels.outputPrefix) \(output)\n\(labels.originalFilePrefix): \(sourceDetails)")
            }
            candidates.append("\(primary)\n\(labels.originalFilePrefix): \(sourceDetails)")
        } else if let output, !output.isEmpty {
            candidates.append("\(primary)\n\(labels.outputPrefix): \(output)")
        }
        candidates.append(primary)
        candidates.append(summary)

        var result: [String] = []
        var seen = Set<String>()
        for item in candidates where !item.isEmpty {
            if seen.insert(item).inserted {
                result.append(item)
            }
        }
        if result.isEmpty {
            result.append(labels.fallbackTitle)
        }
        return result
    }
}
