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
        isSpokenWord
            ? [.skipBackward, .slowerPlaybackRate, .playbackRate, .fasterPlaybackRate, .skipForward,
               .like, .audioQuality, .audioBadge, .queue, .audioFormat, .audioBitRate, .audioResolution]
            : [.shuffle, .repeatMode, .like, .audioQuality, .audioBitRate, .audioBadge, .queue, .songActions, .album, .artist, .audioFormat, .audioResolution]
    }

    public static func defaults(isSpokenWord: Bool) -> [Self] {
        Array(available(isSpokenWord: isSpokenWord).prefix(CarPlayLayoutConfiguration.maximumNowPlayingButtonCount))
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
            block.itemLimit = kind == .shortcuts ? 4 : 6
            return block
        }
        return configuration
    }

    public func nowPlayingButtons(isSpokenWord: Bool) -> [CarPlayNowPlayingAction] {
        let saved = isSpokenWord ? customSpokenWordButtons : customNowPlayingButtons
        let available = CarPlayNowPlayingAction.available(isSpokenWord: isSpokenWord)
        return Array(Self.unique(saved ?? CarPlayNowPlayingAction.defaults(isSpokenWord: isSpokenWord))
            .filter { available.contains($0) }.prefix(Self.maximumNowPlayingButtonCount))
    }

    public mutating func setNowPlayingButtons(_ buttons: [CarPlayNowPlayingAction], isSpokenWord: Bool) {
        if isSpokenWord { customSpokenWordButtons = buttons }
        else { customNowPlayingButtons = buttons }
    }

    public func visibleNowPlayingButtons(isSpokenWord: Bool, isLiveRadio: Bool, supportsPlaybackRate: Bool) -> [CarPlayNowPlayingAction] {
        guard !minimalNowPlaying, !isLiveRadio else { return [] }
        return nowPlayingButtons(isSpokenWord: isSpokenWord).filter {
            (!$0.isPlaybackRateControl || supportsPlaybackRate) && ($0 != .queue || topRightAction != .queue)
        }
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
        self = Self()
        customTabs = tabs
        siriPresentation = siri
        customNowPlayingButtons = musicButtons
        customSpokenWordButtons = spokenButtons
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
        nowPlayingButtons(isSpokenWord: isSpokenWord).filter { $0 != .queue || topRightAction != .queue }
    }

    /// 还能放进这一排的:同一份可选清单里没摆上的,右上角占着的队列键除外。
    public func addableNowPlayingButtons(isSpokenWord: Bool) -> [CarPlayNowPlayingAction] {
        let current = editableNowPlayingButtons(isSpokenWord: isSpokenWord)
        return CarPlayNowPlayingAction.available(isSpokenWord: isSpokenWord).filter {
            !current.contains($0) && ($0 != .queue || topRightAction != .queue)
        }
    }

    /// 点一颗键时列出的选择:它自己在最前(打勾),后面是还能放进来的。五颗都摆满时也能直接换,不必先删一颗。
    public func nowPlayingButtonReplacements(for action: CarPlayNowPlayingAction, isSpokenWord: Bool) -> [CarPlayNowPlayingAction] {
        [action] + addableNowPlayingButtons(isSpokenWord: isSpokenWord)
    }

    /// 把一颗键原地换成另一颗,位置不变;新键已经在这一排里时两颗对调。换不了(同一颗、不在这一排、
    /// 这份清单里没有、或是右上角占着的队列键)返回 false,什么也不改。
    @discardableResult
    public mutating func replaceNowPlayingButton(
        _ action: CarPlayNowPlayingAction, with replacement: CarPlayNowPlayingAction, isSpokenWord: Bool
    ) -> Bool {
        var buttons = editableNowPlayingButtons(isSpokenWord: isSpokenWord)
        guard action != replacement, let index = buttons.firstIndex(of: action),
              CarPlayNowPlayingAction.available(isSpokenWord: isSpokenWord).contains(replacement),
              replacement != .queue || topRightAction != .queue else { return false }
        if let other = buttons.firstIndex(of: replacement) {
            buttons.swapAt(index, other)
        } else {
            buttons[index] = replacement
        }
        setNowPlayingButtons(buttons, isSpokenWord: isSpokenWord)
        return true
    }
}

/// Pure presentation and bitrate-selection policy for the CarPlay Now Playing
/// audio-quality modal popup (`CPAlertTemplate`).
///
/// 「前往专辑」「前往艺人」也放在这里:码率键一个不少地放得下时跟在码率键后面;放不下(能切码率的源
/// 码率键已占满弹窗)就改成推一页列表 —— 正在播放页上只能再推列表,动作表单和弹窗一样只容几个键。
/// 能切码率、弹窗却连两个码率键都放不下(车机只给一个键)时,有没有去处都推列表,码率各档在列表里选;
/// 只有既不能切码率、又没有去处时,才是只带「好」的弹窗。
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
            goToArtist: String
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
        case selectQuality(StreamQualityPreference)
        case dismiss
        case goToAlbum
        case goToArtist
    }

    /// 弹窗(`CPAlertTemplate`)还是推一页列表。
    public enum Layout: Sendable, Equatable {
        case alert
        case list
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
        public let isCancelStyle: Bool

        public init(title: String, kind: ActionKind, isSelected: Bool, isCancelStyle: Bool) {
            self.title = title
            self.kind = kind
            self.isSelected = isSelected
            self.isCancelStyle = isCancelStyle
        }
    }

    public struct Presentation: Sendable, Equatable {
        public let titleVariants: [String]
        /// 弹窗时是弹窗上的键;列表时是列表里的行(规格那一行除外,它由 `titleVariants` 给)。
        public let actions: [Action]
        public var layout: Layout = .alert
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
        let limit = max(1, maximumActionCount)
        func qualityAction(_ preset: StreamQualityPreference) -> Action {
            let selected = preset == activePreference
            let baseTitle = labels.title(for: preset)
            return Action(
                title: selected ? "✓ \(baseTitle)" : baseTitle,
                kind: selected ? .dismiss : .selectQuality(preset),
                isSelected: selected,
                isCancelStyle: selected
            )
        }
        let actions: [Action]
        if supportsBitrateSwitching, limit >= 2 {
            actions = horizontalPresets(activePreference: activePreference, limit: limit).map(qualityAction)
        } else {
            actions = [
                Action(title: labels.ok, kind: .dismiss, isSelected: false, isCancelStyle: true)
            ]
        }
        var destinations: [Action] = []
        if navigation.hasAlbum {
            destinations.append(Action(title: labels.goToAlbum, kind: .goToAlbum, isSelected: false, isCancelStyle: false))
        }
        if navigation.hasArtist {
            destinations.append(Action(title: labels.goToArtist, kind: .goToArtist, isSelected: false, isCancelStyle: false))
        }
        // 能切码率,弹窗却连两个码率键都放不下:弹窗里只剩「好」,码率选不了,改推列表。
        let bitrateDoesNotFit = supportsBitrateSwitching && limit < 2
        guard !destinations.isEmpty || bitrateDoesNotFit else { return Presentation(titleVariants: titles, actions: actions) }
        // 码率键原样留着、再加上去处还放得下:仍是弹窗。只有「好」时去处排在前面,「好」压最后。
        if !bitrateDoesNotFit, actions.count + destinations.count <= limit {
            let combined = supportsBitrateSwitching && limit >= 2 ? actions + destinations : destinations + actions
            return Presentation(titleVariants: titles, actions: combined)
        }
        // 放不下:推一页列表。列表没有弹窗那样的个数限制,码率各档全列出来(当前那档打勾,点了只是返回)。
        let rows = (supportsBitrateSwitching ? StreamQualityPreference.allCases.map(qualityAction) : []) + destinations
        return Presentation(titleVariants: titles, actions: rows, layout: .list)
    }

    public static func horizontalPresets(
        activePreference: StreamQualityPreference,
        limit: Int
    ) -> [StreamQualityPreference] {
        switch max(1, limit) {
        case 1:
            return [activePreference]
        case 2:
            return activePreference == .original ? [.original, .kbps320] : [.original, activePreference]
        case 3:
            let middle: StreamQualityPreference
            switch activePreference {
            case .kbps256, .kbps192:
                middle = activePreference
            case .original, .kbps320, .kbps128:
                middle = .kbps320
            }
            return [.original, middle, .kbps128]
        case 4:
            let third: StreamQualityPreference = activePreference == .kbps192 ? .kbps192 : .kbps256
            return [.original, .kbps320, third, .kbps128]
        default:
            return StreamQualityPreference.allCases
        }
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
