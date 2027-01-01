import Foundation
import PrimuseKit

enum SettingsStrings {
    static func text(_ key: String) -> String {
        Bundle.main.localizedString(forKey: key, value: key, table: "SettingsSearch")
    }
}

enum SettingsCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case library, playback, appearance, sync, integrations, security, about
    var id: String { rawValue }

    var title: String { Bundle.main.localizedString(forKey: titleKey, value: titleKey, table: nil) }
    var titleKey: String {
        switch self {
        case .library: "library"
        case .playback: "playback"
        case .appearance: "appearance"
        case .sync: "sync"
        case .integrations: "services_integrations"
        case .security: "security"
        case .about: "about"
        }
    }
    var icon: String {
        switch self {
        case .playback: "waveform"
        case .appearance: "paintpalette"
        case .library: "books.vertical"
        case .sync: "arrow.triangle.2.circlepath"
        case .integrations: "sparkles"
        case .security: "lock.shield"
        case .about: "info.circle"
        }
    }
}

enum SettingsPage: String, CaseIterable, Identifiable, Hashable, Sendable {
    case playback, equalizer, effects, lyrics, transcription
    case home, libraryDisplay, player, appearance
    case themeColor, fullscreen, appIcon, playerStyle
    case sources, scraping, artists, duplicates, deleted, storage
    case cacheSync, cloud, family, appleTV, relay, dlna
    case intelligence, appleMusic, scrobble, comments, siri, carplay, mcp
    case domains, about, versionUpdates, feedback, developerTips, notifications, diagnostics, licenses, keyboard, widgets

    var id: String { "page." + rawValue }
    var category: SettingsCategory {
        switch self {
        // 歌词的来源、翻译、转写、外观本就是同一件事，合成一页挂在播放下面；
        // 在根菜单里拆成并列的几项，反而要来回找。
        case .playback, .equalizer, .effects, .lyrics, .transcription,
             .keyboard, .siri, .carplay: .playback
        case .sources, .scraping, .artists, .duplicates, .deleted, .storage, .cacheSync: .library
        // 评论 API 服务挂在「资料库」页「评分与评论」下面:看别人的评论和写自己的评论是同一件事。
        case .appearance, .themeColor, .player, .fullscreen, .appIcon, .home, .libraryDisplay,
             .widgets, .playerStyle, .comments: .appearance
        case .cloud, .family: .sync
        // Apple TV 与投放本就是对外连接的一种，不值得单开一个只有两项的分类。
        case .intelligence, .appleMusic, .scrobble, .dlna, .appleTV, .relay, .notifications, .mcp: .integrations
        case .domains: .security
        case .about, .versionUpdates, .feedback, .developerTips, .diagnostics, .licenses: .about
        }
    }
    var titleKey: String {
        switch self {
        case .playback: "playback_settings"
        case .equalizer: "equalizer"
        case .effects: "audio_effects"
        case .lyrics: "lyrics_settings_title"
        case .transcription: "lyrics_transcription_settings_title"
        case .appearance: "interface_editor_settings"
        case .themeColor: "theme_color_title"
        case .player: "interface_editor_player"
        case .fullscreen: "fullscreen_effect_settings_title"
        case .playerStyle: "player_style_editor_title"
        case .appIcon: "app_icon"
        case .home: "interface_editor_home"
        case .libraryDisplay: "interface_editor_library"
        case .sources: "manage_sources"
        case .scraping: "metadata_scraping"
        case .artists: "artist_name_settings_title"
        case .duplicates: "dup_title"
        case .deleted: "recently_deleted"
        case .storage: "storage_management"
        case .cacheSync: "cache_sync_title"
        case .cloud: "icloud_sync_title"
        case .family: "family_sharing_title"
        case .appleTV: "settings_appletv_section"
        case .relay: "settings_relay_section"
        case .dlna: "settings_dlna_section"
        case .intelligence: "ai_settings_title"
        case .appleMusic: "settings_apple_music_section"
        case .scrobble: "scrobble_title"
        case .comments: "comments_service_title"
        case .siri: "Siri & Shortcuts"
        case .carplay: "CarPlay"
        case .domains: "trusted_domains"
        case .about: "about"
        case .versionUpdates: "about_versions"
        case .feedback: "about_feedback"
        case .developerTips: "developer_tips"
        case .notifications: "notifications_section"
        case .diagnostics: "diagnostics_title"
        case .licenses: "licenses"
        case .keyboard: "keyboard_shortcuts_title"
        case .widgets: "Widgets"
        case .mcp: "mcp_settings_title"
        }
    }

    /// 列表行的符号。此前每一行在 iOS 设置页里各写各的，页面与图标的对应关系
    /// 散落在视图里，分组一改就得逐行跟着搬。
    var icon: String {
        switch self {
        case .playback: "play.circle"
        case .equalizer: "slider.horizontal.3"
        case .effects: "waveform.badge.plus"
        case .lyrics: "character.bubble"
        case .transcription: "waveform.and.person.filled"
        case .appearance: "circle.lefthalf.filled"
        case .themeColor: "paintpalette"
        case .player: "play.rectangle"
        case .fullscreen: "viewfinder.rectangular"
        case .playerStyle: "rectangle.bottomthird.inset.filled"
        case .appIcon: "app.badge"
        case .home: "house"
        case .libraryDisplay: "books.vertical"
        case .sources: "externaldrive.connected.to.line.below"
        case .scraping: "wand.and.stars"
        case .artists: "person.2"
        case .duplicates: "square.stack.3d.up.badge.automatic"
        case .deleted: "trash"
        case .storage: "internaldrive"
        case .cacheSync: "arrow.triangle.2.circlepath"
        case .cloud: "icloud"
        case .family: "person.2.fill"
        case .appleTV: "appletv"
        case .relay: "arrow.up.forward.app"
        case .dlna: "antenna.radiowaves.left.and.right"
        case .intelligence: "sparkles"
        case .appleMusic: "applelogo"
        case .scrobble: "music.note.list"
        case .comments: "bubble.left.and.text.bubble.right"
        case .siri: "waveform"
        case .carplay: "car"
        case .domains: "lock.shield"
        case .about: "info.circle"
        case .versionUpdates: "arrow.triangle.2.circlepath"
        case .feedback: "bubble.left.and.bubble.right"
        case .developerTips: "heart"
        case .notifications: "bell.badge"
        case .diagnostics: "stethoscope"
        case .licenses: "doc.text"
        case .keyboard: "keyboard"
        case .widgets: "rectangle.grid.2x2"
        case .mcp: "network"
        }
    }
    var title: String {
        if self == .siri { return SettingsStrings.text(titleKey) }
        return Bundle.main.localizedString(forKey: titleKey, value: titleKey, table: self == .cacheSync ? "CacheSync" : nil)
    }
    /// 是否在设置根列表里单独占一行。
    ///
    /// 缓存同步就是「存储」页开着同步面板的同一个视图，转写是「歌词」页里的一个
    /// 入口 —— 它们在根菜单里再列一遍，只会让人以为是别的东西。两者仍是有效的
    /// 跳转目标，设置搜索直接命中。
    var isListed: Bool {
        // 外观这一组现在按「哪个界面」列：首页、资料库、播放器、设置页。
        // 主题色与 App 图标收进设置页，全屏效果与播放页样式收进播放器 —— 它们改的都是那个
        // 界面的样子，摊在根菜单上就看不出改的是哪儿。都仍可被设置搜索命中。
        // about 与 appleTV 不是可跳转的页面，只是设置搜索用来定位根列表上那一行
        // 的锚点（版本信息、Apple TV 推送按钮都直接长在根列表里）。当成普通行
        // 渲染会推出一个空白页。
        ![.cacheSync, .transcription, .themeColor, .appIcon, .fullscreen, .playerStyle,
          .appleTV, .about, .diagnostics, .comments].contains(self)
    }

    var available: Bool {
        #if os(macOS)
        // 评论 API 服务在 Mac 上是「外观」页资料库那一组里的一行,点开是弹框,不单占侧栏一页。
        return [.playback, .equalizer, .effects, .lyrics, .transcription,
                .appearance, .scraping, .artists,
                .deleted, .storage, .cacheSync, .cloud, .intelligence, .appleMusic, .scrobble,
                .domains, .about, .keyboard, .widgets, .siri, .notifications, .mcp].contains(self)
        #else
        // Apple Music 的授权与同步都在音乐源那一行上完成, iOS 不再单开一页
        // 只有"授权 + 同步"两件事的设置页。macOS 那页有资料库同步、目录搜索
        // 等真正的开关, 保留。
        return self != .keyboard && self != .widgets && self != .appleMusic && self != .mcp
        #endif
    }
}

struct SettingDefinition: Identifiable, Hashable, Sendable {
    let id: String
    let titleKey: String
    var table: String? = nil
    let iosPage: SettingsPage?
    let macPage: SettingsPage?
    var keywords: [String] = []
    var anchor: String? = nil
    var macAnchor: String? = nil
    var usesKitLocalization = false
    var hint: String? = nil
    /// 只在 Debug / TestFlight 构建里存在的行。正式版里要从搜索索引摘掉,
    /// 否则用户搜得到一条点进去什么也没有的结果。
    var requiresDiagnosticBuild = false
    /// 只有系统能放动态封面（iOS / macOS 26 起）时才有的行。
    var requiresAnimatedNowPlayingArtwork = false
    /// 只有锁屏能把封面铺满全屏（iPhone、iPad，iOS 26 起）时才有的行。
    var requiresFullScreenLockScreenArtwork = false

    var page: SettingsPage? {
        #if os(macOS)
        macPage
        #else
        iosPage
        #endif
    }
    var title: String {
        let text = usesKitLocalization ? PMString(titleKey)
            : Bundle.main.localizedString(forKey: titleKey, value: titleKey, table: table)
        return text
    }
    var isPage: Bool { id.hasPrefix("page.") }
    var anchorID: String {
        #if os(macOS)
        macAnchor ?? anchor ?? id
        #else
        anchor ?? id
        #endif
    }
    var path: String {
        guard let page else { return "" }
        if page == .cacheSync {
            #if os(macOS)
            let parent = String(localized: "mac_sidebar_tools")
            #else
            let parent = SettingsPage.storage.title
            #endif
            return isPage ? parent : parent + " › " + page.title
        }
        #if os(macOS)
        return isPage ? String(localized: "settings_title") : page.title
        #else
        if page == .about || page == .appleTV { return page.category.title }
        if id == SettingsCatalogData.minimalLyricsControlsID {
            return [page.category.title, page.title, String(localized: "listening_space_music"),
                    String(localized: "player_controls_surface_lyrics")].joined(separator: " › ")
        }
        if page == .comments {
            let parent = page.category.title + " › " + SettingsPage.libraryDisplay.title
            return isPage ? parent : parent + " › " + page.title
        }
        return isPage ? page.category.title : page.category.title + " › " + page.title
        #endif
    }
}

enum SettingsCatalog {
    static let definitions: [SettingDefinition] = SettingsPage.allCases.map { page in
        SettingDefinition(
            id: page.id, titleKey: page.titleKey,
            table: page == .cacheSync ? "CacheSync" : (page == .siri ? "SettingsSearch" : nil),
            iosPage: page, macPage: page.category == .about ? .about : page,
            keywords: page == .developerTips ? ["tip", "tip jar", "developer_tips_keyword"] : [page.rawValue],
            anchor: page == .about ? "about.version" : nil
        )
    } + SettingsCatalogData.items

    static let available: [SettingDefinition] = definitions.filter {
        guard $0.page?.available == true else { return false }
        if $0.iosPage == .developerTips, !DeveloperTipStore.enabledForBuild { return false }
        if $0.requiresAnimatedNowPlayingArtwork, !LockScreenMotionArtworkPublisher.isSupportedBySystem { return false }
        if $0.requiresFullScreenLockScreenArtwork, !LockScreenMotionArtworkPublisher.supportsFullScreenArtwork { return false }
        guard $0.requiresDiagnosticBuild else { return true }
        return DiagnosticLogExportPolicy.exposesExportEntry(
            channel: Bundle.main.distributionChannel
        )
    }
    static let byID: [String: SettingDefinition] = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0) })
    /// 建一次要给每条标题做拼音转写、把关键词本地化一遍(上千条,真机约两秒),由 `prewarmSearchIndex()` 在后台先建好。
    static let index = makeSearchIndex()

    static func makeSearchIndex() -> SettingsSearchIndex {
        SettingsSearchIndex(documents: available.map {
            SettingsSearchDocument(id: $0.id, title: $0.title, path: $0.path,
                                   keywords: $0.keywords + $0.keywords.map { Bundle.main.localizedString(forKey: $0, value: $0, table: nil) },
                                   isPage: $0.isPage)
        })
    }

    /// 进设置页时(底部标签布局在启动空闲时预建设置页也会走到)在后台把搜索索引建好,第一次打字不在主线程上建。
    /// 后台还没建完就开始搜时,搜索等这一次建完(`static let` 只建一次),不会在主线程上再整表转写一遍。
    @discardableResult
    static func prewarmSearchIndex() -> Task<Void, Never> {
        Task.detached(priority: .utility) { _ = index }
    }

    static func search(_ text: String, showsIntelligence: Bool = true, showsTips: Bool = false) -> [SettingDefinition] {
        index.search(text).compactMap { byID[$0] }.filter {
            (showsIntelligence || $0.page != .intelligence) && (showsTips || $0.iosPage != .developerTips)
        }
    }

}
