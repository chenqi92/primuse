import Foundation

/// Apple TV 设置页左栏的分类，顺序就是左栏的顺序。
///
/// rawValue 只给截图 / 取证路由（`TV_SETTINGS_CATEGORY`）和无障碍标识用，不存盘。
public enum TVSettingsCategory: String, CaseIterable, Sendable {
    case general
    case appearance
    case playback
    /// 播放页本身：全屏效果、播放页背景、动态封面、背景图缓存。
    case player
    case lyrics
    case library
    /// 媒体服务器搜索、智能功能，以及 Apple Music 与 Siri 的授权。
    case search
    case sync
    case about
}

extension TVSettingsCategory {
    /// 左栏这一类的 SF Symbol。
    public var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintpalette"
        case .playback: "play.circle"
        case .player: "music.note.tv"
        case .lyrics: "quote.bubble"
        case .library: "books.vertical"
        case .search: "magnifyingglass"
        case .sync: "icloud"
        case .about: "info.circle"
        }
    }

    /// 截图 / 取证路由打开设置时停在哪一类。直接打开的子页在哪一类就停在哪一类，
    /// 关掉子页时焦点才能回到打开它的那一行。
    /// - Parameters:
    ///   - screen: `TV_SCREEN`。
    ///   - scrapeDebug: `TV_SCRAPE_DEBUG`（"settings" 时直接打开刮削设置）。
    ///   - requested: `TV_SETTINGS_CATEGORY`，分类的 rawValue；认不出时按通用。
    public static func debugLanding(screen: String?, scrapeDebug: String?, requested: String?) -> TVSettingsCategory {
        switch screen {
        case "effectPicker", "playerBackdrop": return .player
        case "themePicker": return .appearance
        case "diagnostics": return .about
        case "scrobble": return .library
        default: break
        }
        if scrapeDebug == "settings" { return .library }
        return requested.flatMap(TVSettingsCategory.init(rawValue:)) ?? .general
    }
}

/// 设置页里按 Menu（遥控器返回）时做什么。
public enum TVSettingsExitAction: Equatable, Sendable {
    /// 关掉开着的子页（子页自己没接住、冒泡上来的 Menu）。
    case closeSubpage
    /// 焦点在右边的设置行上：回到左栏的当前分类。
    case returnToCategories
    /// 整页弹出的设置、焦点在左栏：关掉设置。
    case dismissSettings
    /// 嵌在系统侧栏里、焦点在左栏：不拦，交给系统展开侧栏。
    case passToSystem
}

public enum TVSettingsExitPolicy {
    public static func action(
        hasOpenSubpage: Bool,
        isInCategoryColumn: Bool,
        isEmbeddedInSidebar: Bool
    ) -> TVSettingsExitAction {
        if hasOpenSubpage { return .closeSubpage }
        if !isInCategoryColumn { return .returnToCategories }
        return isEmbeddedInSidebar ? .passToSystem : .dismissSettings
    }
}

/// 设置 › 通用 › 导航样式：按了其中一种以后做什么。
public enum TVNavigationStyleChoice: Equatable, Sendable {
    /// 写进 `TVNavigationStyle.storageKey`，并把 `TVNavigationStyle.promptedKey` 记成 true。
    case store(TVNavigationStyle)
    /// 系统不够新、按了侧栏：说明要 tvOS 26，什么都不写。
    case explainRequirement
    /// 什么都不做。系统不够新时按经典：本来就是经典；也不记成问过，
    /// 以后系统升上来，启动时还按升级用户问一次。
    case ignore

    public static func choose(_ style: TVNavigationStyle, supportsSidebar: Bool) -> TVNavigationStyleChoice {
        guard supportsSidebar else { return style == .sidebar ? .explainRequirement : .ignore }
        return .store(style)
    }
}

extension TVTabBarConfiguration {
    /// 菜单编辑页列出的页。系统侧栏里搜索固定在最上、不认隐藏标记，编辑页不列它。
    public func listedItems(sidebar: Bool) -> [TVTabBarItem] {
        sidebar ? order.filter { $0 != .search } : order
    }

    /// 能不能在列出的页里往前（负数）或往后（正数）挪。
    public func canMoveListed(_ item: TVTabBarItem, by offset: Int, sidebar: Bool) -> Bool {
        let listed = listedItems(sidebar: sidebar)
        guard offset != 0, let index = listed.firstIndex(of: item) else { return false }
        return listed.indices.contains(index + offset)
    }

    /// 挪到列出的页里第 `offset` 个邻居的另一边。存盘顺序里隔着没列出的页（侧栏样式下的搜索）时
    /// 一起越过，不然按一下看起来没动。经典样式下与 `move(_:by:)` 相同。
    public mutating func moveListed(_ item: TVTabBarItem, by offset: Int, sidebar: Bool) {
        let listed = listedItems(sidebar: sidebar)
        guard offset != 0, let index = listed.firstIndex(of: item),
              listed.indices.contains(index + offset) else { return }
        let neighbor = listed[index + offset]
        let step = offset < 0 ? -1 : 1
        while let position = order.firstIndex(of: item), let target = order.firstIndex(of: neighbor),
              step < 0 ? position > target : position < target {
            move(item, by: step)
        }
    }
}
