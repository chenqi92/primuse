import Foundation

/// 音乐播放页「更多」菜单里可以整组挪动的几组(#611)。最上面那一排快捷按钮不在这里，位置不变。
/// rawValue 会存进配置并经 iCloud 同步，发布后不能改。
public enum NowPlayingMenuGroup: String, CaseIterable, Identifiable, Hashable, Sendable {
    case modes
    case song
    case go
    case playback

    public var id: String { rawValue }

    /// 每组默认的项和顺序，和设置页「『更多』菜单」里列的一样。
    public var defaultItems: [NowPlayingMenuItem] {
        switch self {
        case .modes:
            [.shuffle, .shufflePreference, .repeatMode, .karaoke, .singAlong, .medley, .continueMedley]
        case .song:
            [
                .scrape, .reloadLyrics, .songRadio, .similarSongs, .comments, .dislike,
                .playbackRange, .clipExport, .savedTransition, .shuffleLink,
                .editTags, .editLyrics, .exportText,
            ]
        case .go:
            [.showInLibrary, .songInfo, .goToAlbum, .goToArtist, .openInAppleMusic]
        case .playback:
            Self.playbackShortcuts + Self.playbackSections.flatMap { $0 }
        }
    }

    /// 默认布局把这些快捷操作放在四组前面。调整播放组后，按编辑器里的位置一起排列。
    private static let playbackShortcuts: [NowPlayingMenuItem] = [
        .miniPlayerLyrics, .miniPlayerArtistInGaps, .floatingLyrics, .fullScreenEffect, .lockControls, .lyrics, .queue, .orientation,
    ]
    fileprivate static let playbackSections: [[NowPlayingMenuItem]] = [
        [.cast],
        [.lyricsWeight],
        [.lyricsFontSize, .lyricsFont, .lyricsScrollMotion, .translationFontSize, .lyricsTiming, .lyricsTranslation],
        [.lyricsMotion, .sleepTimer, .equalizer, .audioEffects, .mixWithOthers, .musicHaptics, .playbackRate, .pitch],
        [.carousel],
    ]
}

/// 播放页画「更多」菜单时用的顺序：已经去掉认不出的名字、补齐了新加的项。
public struct NowPlayingMenuOrder: Equatable, Sendable {
    public let groups: [NowPlayingMenuGroup]
    private let itemsByGroup: [NowPlayingMenuGroup: [NowPlayingMenuItem]]

    public static let `default` = NowPlayingMenuOrder(stored: .init())

    init(stored: NowPlayingMenuOrderStorage) {
        groups = Self.resolve(stored.groups, defaults: NowPlayingMenuGroup.allCases, from: NowPlayingMenuGroup.init(rawValue:))
        var items: [NowPlayingMenuGroup: [NowPlayingMenuItem]] = [:]
        for group in NowPlayingMenuGroup.allCases {
            items[group] = Self.resolve(
                stored.items?[group.rawValue], defaults: group.defaultItems, from: NowPlayingMenuItem.init(rawValue:)
            )
        }
        itemsByGroup = items
    }

    public func items(in group: NowPlayingMenuGroup) -> [NowPlayingMenuItem] {
        itemsByGroup[group] ?? group.defaultItems
    }

    public var keepsPlaybackShortcutsAtTop: Bool {
        groups.last == .playback && items(in: .playback) == NowPlayingMenuGroup.playback.defaultItems
    }

    public var playbackSections: [[NowPlayingMenuItem]] {
        keepsPlaybackShortcutsAtTop ? NowPlayingMenuGroup.playbackSections : [items(in: .playback)]
    }

    /// 存下来的顺序里认得的按存的排；存的时候还没有的项插在它默认的前一项后面，
    /// 前面一项都不在时放最前，以后新加的项也落在接近默认的位置。
    static func resolve<T: Hashable>(_ stored: [String]?, defaults: [T], from make: (String) -> T?) -> [T] {
        guard let stored else { return defaults }
        let allowed = Set(defaults)
        var seen = Set<T>()
        var result = stored.compactMap(make).filter { allowed.contains($0) && seen.insert($0).inserted }
        for (index, value) in defaults.enumerated() where !seen.contains(value) {
            let anchor = defaults[..<index].reversed().first { seen.contains($0) }
            let position = anchor.flatMap { result.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            result.insert(value, at: position)
            seen.insert(value)
        }
        return result
    }
}

/// 存进配置的样子：组的顺序与每组里项的顺序，和默认一样的不存；认不出的名字原样留着，
/// 别的版本写进来的新组、新项在这台设备上看不到，但改顺序时不会被抹掉。
struct NowPlayingMenuOrderStorage: Equatable, Sendable {
    var groups: [String]?
    var items: [String: [String]]?

    init(groups: [String]? = nil, items: [String: [String]]? = nil) {
        self.groups = groups
        self.items = items?.isEmpty == true ? nil : items
    }

    var isDefault: Bool { groups == nil && items == nil }
}

extension NowPlayingControlLayout {
    public var menuOrder: NowPlayingMenuOrder { NowPlayingMenuOrder(stored: storedMenuOrder) }

    public var hasCustomMenuOrder: Bool { !storedMenuOrder.isDefault }

    public func movingMenuGroups(fromOffsets source: IndexSet, toOffset destination: Int) -> NowPlayingControlLayout {
        let current = menuOrder.groups
        let moved = Self.moving(current, fromOffsets: source, toOffset: destination)
        guard moved != current else { return self }
        var copy = self
        copy.storedMenuOrder.groups = Self.storedOrder(
            moved.map(\.rawValue), defaults: NowPlayingMenuGroup.allCases.map(\.rawValue),
            previous: storedMenuOrder.groups
        )
        return copy
    }

    /// `displayed` 是设置页里这一组实际列出来的项(有的项只在某些设备上出现)，挪的是它们之间的先后，
    /// 没列出来的项留在原位。
    public func movingMenuItems(
        in group: NowPlayingMenuGroup,
        displayed: [NowPlayingMenuItem],
        fromOffsets source: IndexSet,
        toOffset destination: Int
    ) -> NowPlayingControlLayout {
        let current = menuOrder.items(in: group)
        let shown = displayed.filter(current.contains)
        let reordered = Self.moving(shown, fromOffsets: source, toOffset: destination)
        guard reordered != shown else { return self }
        let shownSet = Set(shown)
        var next = reordered.makeIterator()
        let full = current.map { shownSet.contains($0) ? next.next() ?? $0 : $0 }
        var items = storedMenuOrder.items ?? [:]
        items[group.rawValue] = Self.storedOrder(
            full.map(\.rawValue), defaults: group.defaultItems.map(\.rawValue),
            previous: storedMenuOrder.items?[group.rawValue]
        )
        var copy = self
        copy.storedMenuOrder = NowPlayingMenuOrderStorage(groups: storedMenuOrder.groups, items: items)
        return copy
    }

    /// 「更多」菜单的顺序回到默认，显隐不动。
    public func resettingMenuOrder() -> NowPlayingControlLayout {
        var copy = self
        copy.storedMenuOrder = NowPlayingMenuOrderStorage()
        return copy
    }

    private static func moving<T>(_ values: [T], fromOffsets source: IndexSet, toOffset destination: Int) -> [T] {
        let valid = source.filter { values.indices.contains($0) }
        let moving = valid.sorted().map { values[$0] }
        var rest = values.enumerated().filter { !valid.contains($0.offset) }.map(\.element)
        let insertion = max(0, min(destination - valid.filter { $0 < destination }.count, rest.count))
        rest.insert(contentsOf: moving, at: insertion)
        return rest
    }

    /// 和默认一样时不存；否则存新的顺序，原来存着的认不出的名字接在后面。
    private static func storedOrder(_ order: [String], defaults: [String], previous: [String]?) -> [String]? {
        guard order != defaults else { return nil }
        let known = Set(defaults)
        var seen = Set(order)
        let unknown = (previous ?? []).filter { !known.contains($0) && seen.insert($0).inserted }
        return order + unknown
    }
}
