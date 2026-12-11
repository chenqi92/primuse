import Foundation
import PrimuseKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 封面视图要读的几项动态封面偏好, 整个 App 共用一份。
///
/// 每个 `@AppStorage` 都是一个独立的偏好观察者, 而这个 App 的键都带点号, SwiftUI 只能
/// 退回到监听整个 UserDefaults 的变更通知: 任何一处写偏好(扫描、补读标签写回时记的
/// 索引标记也算), 屏幕上每张封面的这几个属性都要各自醒来重读一遍, 一屏几十张封面就是
/// 上百次, 都压在写偏好的那一刻。这里只监听一次, 值真变了才通知读过它的视图。
@MainActor
@Observable
final class AnimatedArtworkPreferences {

    private(set) var animatedArtworkEnabled: Bool
    private(set) var animatedArtworkUnmeteredOnly: Bool
    private(set) var motionArtworkServiceEnabled: Bool
    /// 旧版单独保存的服务地址及其启用状态。
    private(set) var motionArtworkEndpoints: MotionArtworkEndpointList
    private(set) var configuredMotionArtworkEndpoints: [MotionArtworkEndpoint]
    private(set) var motionArtworkServiceSource: String
    private(set) var importedMotionArtworkRevision = 0
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var scraperObserver: NSObjectProtocol?
    /// 上次解码的那份原始数据：偏好每写一次都会回调，数据没变就不必再解 JSON。
    @ObservationIgnored private var motionArtworkEndpointsData: Data?
    @ObservationIgnored private var scraperSettingsData: Data?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        scraperSettingsData = defaults.data(forKey: ScraperSettings.defaultsKey)
        configuredMotionArtworkEndpoints = ScraperSettings.load(defaults: defaults).configuredMotionArtworkEndpoints
        Self.migrateLegacyMotionArtworkEndpoint(in: defaults)
        animatedArtworkEnabled = Self.bool(
            PlayerAppearancePreferences.animatedArtworkEnabledKey,
            default: PlayerAppearancePreferences.animatedArtworkEnabledByDefault,
            in: defaults
        )
        animatedArtworkUnmeteredOnly = Self.bool(
            PlayerAppearancePreferences.animatedArtworkUnmeteredOnlyKey,
            default: PlayerAppearancePreferences.animatedArtworkUnmeteredOnlyByDefault,
            in: defaults
        )
        motionArtworkServiceEnabled = Self.bool(
            PlayerAppearancePreferences.motionArtworkServiceEnabledKey,
            default: PlayerAppearancePreferences.motionArtworkServiceEnabledByDefault,
            in: defaults
        )
        let endpointsData = defaults.data(forKey: PlayerAppearancePreferences.motionArtworkEndpointsKey)
        motionArtworkEndpointsData = endpointsData
        motionArtworkEndpoints = MotionArtworkEndpointList(data: endpointsData)
        motionArtworkServiceSource = defaults.string(forKey: PlayerAppearancePreferences.motionArtworkServiceSourceKey) ?? ""
        scraperObserver = NotificationCenter.default.addObserver(
            forName: .primuseScraperConfigDidChange, object: nil, queue: .main
        ) { [weak self] notification in
            let changedIDs = Set(notification.userInfo?["ids"] as? [String] ?? [])
            MainActor.assumeIsolated {
                guard let self else { return }
                self.importedMotionArtworkRevision &+= 1
                self.configuredMotionArtworkEndpoints = ScraperSettings.load(defaults: self.defaults).configuredMotionArtworkEndpoints
                var list = self.motionArtworkEndpoints
                for endpoint in list.endpoints {
                    guard let id = endpoint.scraperID, changedIDs.contains(id) else { continue }
                    if let config = ScraperConfigStore.shared.config(for: id), config.isDeleted != true,
                       let dynamic = config.dynamicCover {
                        list.updateScraper(id: id, name: config.name, url: dynamic.url)
                    } else {
                        list.removeScraper(id: id)
                    }
                }
                self.setMotionArtworkEndpoints(list)
            }
        }
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            // 变更通知在写偏好的那条线程上同步送达。
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.refresh() }
            } else {
                Task { @MainActor in self?.refresh() }
            }
        }
    }
}

extension AnimatedArtworkPreferences {
    static let shared = AnimatedArtworkPreferences()

    private func refresh() {
        let scraperData = defaults.data(forKey: ScraperSettings.defaultsKey)
        if scraperSettingsData != scraperData {
            scraperSettingsData = scraperData
            let builtIns = ScraperSettings.load(defaults: defaults).configuredMotionArtworkEndpoints
            if configuredMotionArtworkEndpoints != builtIns { configuredMotionArtworkEndpoints = builtIns }
        }
        let enabled = Self.bool(
            PlayerAppearancePreferences.animatedArtworkEnabledKey,
            default: PlayerAppearancePreferences.animatedArtworkEnabledByDefault,
            in: defaults
        )
        if animatedArtworkEnabled != enabled { animatedArtworkEnabled = enabled }
        let unmeteredOnly = Self.bool(
            PlayerAppearancePreferences.animatedArtworkUnmeteredOnlyKey,
            default: PlayerAppearancePreferences.animatedArtworkUnmeteredOnlyByDefault,
            in: defaults
        )
        if animatedArtworkUnmeteredOnly != unmeteredOnly { animatedArtworkUnmeteredOnly = unmeteredOnly }
        let serviceEnabled = Self.bool(
            PlayerAppearancePreferences.motionArtworkServiceEnabledKey,
            default: PlayerAppearancePreferences.motionArtworkServiceEnabledByDefault,
            in: defaults
        )
        if motionArtworkServiceEnabled != serviceEnabled { motionArtworkServiceEnabled = serviceEnabled }
        let endpointsData = defaults.data(forKey: PlayerAppearancePreferences.motionArtworkEndpointsKey)
        if endpointsData != motionArtworkEndpointsData {
            motionArtworkEndpointsData = endpointsData
            let endpoints = MotionArtworkEndpointList(data: endpointsData)
            if motionArtworkEndpoints != endpoints { motionArtworkEndpoints = endpoints }
        }
        let source = defaults.string(forKey: PlayerAppearancePreferences.motionArtworkServiceSourceKey) ?? ""
        if motionArtworkServiceSource != source { motionArtworkServiceSource = source }
    }

    var standaloneMotionArtworkEndpoints: [MotionArtworkEndpoint] {
        motionArtworkEndpoints.endpoints.filter { $0.scraperID == nil }
    }

    var allMotionArtworkEndpoints: MotionArtworkEndpointList {
        let saved = motionArtworkEndpoints.endpoints
        let configured = configuredMotionArtworkEndpoints.map { source in
            var endpoint = source
            if saved.contains(where: { $0.scraperID == source.scraperID && !$0.isEnabled }) {
                endpoint.isEnabled = false
            }
            return endpoint
        }
        return MotionArtworkEndpointList(endpoints: configured + standaloneMotionArtworkEndpoints)
    }

    static func motionSourcesAreEnabled(in defaults: UserDefaults) -> Bool {
        bool(PlayerAppearancePreferences.motionArtworkServiceEnabledKey,
             default: PlayerAppearancePreferences.motionArtworkServiceEnabledByDefault, in: defaults)
            && MotionArtworkServiceSource.resolved(defaults.string(forKey: PlayerAppearancePreferences.motionArtworkServiceSourceKey) ?? "",
                                                  hasConfiguredEndpoints: true) == .custom
    }

    static func setEndpointEnabled(_ enabled: Bool, id: String, scraperID: String?, in defaults: UserDefaults) {
        migrateLegacyMotionArtworkEndpoint(in: defaults)
        let key = PlayerAppearancePreferences.motionArtworkEndpointsKey
        let saved = MotionArtworkEndpointList(data: defaults.data(forKey: key))
        var list = saved
        let enableService = enabled && !motionSourcesAreEnabled(in: defaults)
        if enableService {
            // When the removed master switch was off, enabling one row must leave the other rows off.
            for source in ScraperSettings.load(defaults: defaults).configuredMotionArtworkEndpoints {
                if let scraperID = source.scraperID {
                    list.updateScraper(id: scraperID, name: source.name, url: source.url)
                }
            }
            for endpoint in list.endpoints { list.setEnabled(false, id: endpoint.id) }
        }
        let endpointID = scraperID.flatMap { value in list.endpoints.first { $0.scraperID == value }?.id } ?? id
        list.setEnabled(enabled, id: endpointID)
        if list != saved { defaults.set(list.encodedData(), forKey: key) }
        if enableService {
            defaults.set(true, forKey: PlayerAppearancePreferences.motionArtworkServiceEnabledKey)
            defaults.set(MotionArtworkServiceSource.custom.rawValue, forKey: PlayerAppearancePreferences.motionArtworkServiceSourceKey)
        }
    }

    func setStandaloneEndpoint(_ id: String, enabled: Bool) {
        Self.setEndpointEnabled(enabled, id: id, scraperID: nil, in: defaults)
        refresh()
    }

    func moveStandaloneEndpoints(from offsets: IndexSet, to destination: Int) {
        var standalone = MotionArtworkEndpointList(endpoints: standaloneMotionArtworkEndpoints)
        standalone.move(fromOffsets: offsets, toOffset: destination)
        let configured = motionArtworkEndpoints.endpoints.filter { $0.scraperID != nil }
        setMotionArtworkEndpoints(.init(endpoints: configured + standalone.endpoints))
    }

    /// 总开关与用户选择的来源共同决定在线查询是否开启。
    var isMotionArtworkServiceOn: Bool {
        motionArtworkServiceEnabled && MotionArtworkServiceSource.resolved(
            motionArtworkServiceSource,
            hasConfiguredEndpoints: !allMotionArtworkEndpoints.isEmpty
        ) == .custom
    }

    /// 封面视图实际要问的动态封面源，按优先级；开关关着时为空。
    var activeMotionArtworkEndpoints: [MotionArtworkEndpoint] {
        isMotionArtworkServiceOn ? allMotionArtworkEndpoints.usableEndpoints : []
    }

    /// 设置页改动态封面源：写进偏好（`InterfaceLayoutSync` 看到后推 iCloud），内存里这份随即跟上。
    func setMotionArtworkEndpoints(_ endpoints: MotionArtworkEndpointList) {
        guard endpoints != motionArtworkEndpoints, let data = endpoints.encodedData() else { return }
        motionArtworkEndpointsData = data
        motionArtworkEndpoints = endpoints
        defaults.set(data, forKey: PlayerAppearancePreferences.motionArtworkEndpointsKey)
    }

    /// 旧版只有一个服务地址：新列表从没存过时，把它搬成第一条动态封面源，之后不再读旧键。
    /// 只写本机、不算一次编辑 —— App 启动时赶在 `InterfaceLayoutSync` 登记之前调用，云端已有
    /// 别的设备改过的列表时以云端为准，不会被这台设备迁移出来的那一条盖掉。
    static func migrateLegacyMotionArtworkEndpoint(in defaults: UserDefaults = .standard) {
        guard let migrated = MotionArtworkEndpointList.migratingLegacyEndpoint(
            storedData: defaults.data(forKey: PlayerAppearancePreferences.motionArtworkEndpointsKey),
            legacyEndpoint: defaults.string(forKey: PlayerAppearancePreferences.motionArtworkServiceEndpointKey)
        ), let data = migrated.encodedData() else { return }
        defaults.set(data, forKey: PlayerAppearancePreferences.motionArtworkEndpointsKey)
    }

    private static func bool(_ key: String, default value: Bool, in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? value
    }
}

enum PlayerTrackThickness: String, CaseIterable, Identifiable {
    case thin, standard, thick, extraThick

    var id: String { rawValue }
    var titleKey: String { "player_track_thickness_" + rawValue }
    var scale: CGFloat {
        switch self {
        case .thin: 0.7
        case .standard: 1
        case .thick: 1.4
        case .extraThick: 1.8
        }
    }

    static func resolved(_ rawValue: String) -> Self { Self(rawValue: rawValue) ?? .standard }
    var next: Self {
        let index = Self.allCases.firstIndex(of: self) ?? 1
        return Self.allCases[(index + 1) % Self.allCases.count]
    }
}

enum PlayerLyricsWeight: String, CaseIterable, Identifiable {
    case automatic, light, regular, semibold, bold

    var id: String { rawValue }
    var titleKey: String {
        switch self {
        case .automatic: "lyrics_weight_default"
        case .light: "transcript_reader_weight_light"
        case .regular: "transcript_reader_weight_regular"
        case .semibold: "lyrics_weight_semibold"
        case .bold: "lyrics_weight_bold"
        }
    }

    static func resolved(_ rawValue: String) -> Self { Self(rawValue: rawValue) ?? .automatic }
    func resolve(_ original: Font.Weight) -> Font.Weight {
        switch self {
        case .automatic: original
        case .light: .light
        case .regular: .regular
        case .semibold: .semibold
        case .bold: .bold
        }
    }
    var next: Self {
        let index = Self.allCases.firstIndex(of: self) ?? 0
        return Self.allCases[(index + 1) % Self.allCases.count]
    }
}

enum PlayerAppearancePreferences {
    static let miniPlayerLyricsKey = "primuse.player.miniPlayerLyrics"
    static let vividMeshKey = "primuse.player.vividMesh"

    static func usesVividMesh(enabled: Bool, source: PlayerBackdropSource, style: PlayerAmbientStyle) -> Bool {
        enabled && (source == .liquid || (source == .coverAmbient && style == .mesh))
    }

    static let pinsMiniPlayerKey = "primuse.player.pinsMiniPlayer"
    static let pinsMiniPlayerByDefault = false

    /// Mac:点歌之后打开播放页。默认关,点歌仍停在当前页。
    static let opensNowPlayingOnPlayKey = "primuse.player.opensNowPlayingOnPlay"
    static let opensNowPlayingOnPlayByDefault = false
    /// Mac:点的是 MV 时直接全屏播放;关掉时只打开播放页。
    static let musicVideoStartsFullScreenKey = "primuse.player.musicVideoStartsFullScreen"
    static let musicVideoStartsFullScreenByDefault = true

    static var supportsMiniPlayerPinning: Bool {
        #if os(iOS)
        if #available(iOS 26.1, *) { return true }
        #endif
        return false
    }

    /// 手机播放页转成横屏时直接进入所选的全屏效果，转回竖屏时退出(#191)。默认关：
    /// 横屏另有自己的双栏播放页(封面与控件在左、歌词在右)。
    static let entersFullscreenInLandscapeKey = "primuse.player.entersFullscreenInLandscape"
    static let entersFullscreenInLandscapeByDefault = false
    /// 手机播放页跟着手机方向转屏;关掉时播放页停在当时的方向,只按横竖屏切换转(「播放页按钮」的 `.orientation`,
    /// 没摆在页面上时在「更多」里)。
    static let followsDeviceOrientationKey = "primuse.player.followsDeviceOrientation"
    static let followsDeviceOrientationByDefault = true
    /// 原生全屏(竖屏)那一面显示大封面而不是歌词(#311)。记住上次的选择，下次进全屏还是这一面。
    static let immersiveShowsArtworkKey = "primuse.player.immersiveShowsArtwork"
    static let immersiveShowsArtworkByDefault = false
    static let animatedArtworkEnabledKey = "primuse.player.animatedArtworkEnabled"
    static let animatedArtworkEnabledByDefault = true
    static let animatedArtworkUnmeteredOnlyKey = "primuse.player.animatedArtworkUnmeteredOnly"
    static let animatedArtworkUnmeteredOnlyByDefault = true
    /// 「锁屏显示动态封面」：跟随「动态专辑封面」总开关，系统（iOS / macOS 26 起）支持时才显示。
    static let lockScreenAnimatedArtworkKey = "primuse.player.lockScreenAnimatedArtwork"
    static let lockScreenAnimatedArtworkByDefault = true
    /// 「锁屏全屏封面」：封面像壁纸一样铺满锁屏（方形动态封面合成 3:4、静态封面合成静止画面）。
    /// 不跟「动态专辑封面」总开关走；只有 iPhone、iPad（iOS 26 起）锁屏能铺满时才显示。
    static let lockScreenFullScreenArtworkKey = "primuse.player.lockScreenFullScreenArtwork"
    static let lockScreenFullScreenArtworkByDefault = true
    static let motionArtworkServiceEnabledKey = "primuse.player.motionArtworkServiceEnabled"
    static let motionArtworkServiceEnabledByDefault = true
    static let motionArtworkServiceSourceKey = "motionArtworkServiceSource"
    /// 旧版的单个服务地址。现在只在升级时读一次，搬进 `motionArtworkEndpointsKey`，不再同步；
    /// 离线备份的白名单里还留着它，只为旧备份文件能通过校验。
    static let motionArtworkServiceEndpointKey = "primuse.player.motionArtworkServiceEndpoint"
    /// 动态封面源列表（`MotionArtworkEndpointList` 的 JSON），列表顺序就是优先级。
    static let motionArtworkEndpointsKey = "primuse.player.motionArtworkEndpoints.v1"
    static let showsVolumeBarKey = "primuse.player.showsVolumeBar"
    static let showsVolumeBarByDefault = true
    /// 隔空播放键换成此刻出声的那台设备的图标(AirPods、HomePod、车载……)。默认关,照旧是系统那颗。
    /// 键名不带点号(见 #344 的教训)。
    static let airPlayShowsOutputDeviceKey = "playerAirPlayShowsOutputDevice"
    static let airPlayShowsOutputDeviceByDefault = false
    /// 隔空播放键设备图标的不透明度（0.40…1.0，默认 0.72 与底栏其余图标和谐对齐）。
    static let airPlayIconOpacityKey = "playerAirPlayIconOpacity"
    static let airPlayIconOpacityByDefault = PlayerTrackOpacityPolicy.airPlayDefaultOpacity
    /// 普通蓝牙设备在隔空播放键上的默认图标形态（自动 / 入耳式 / 头戴式 / 音箱）。
    static let airPlayBluetoothGlyphKey = "playerAirPlayBluetoothGlyph"

    static func airPlayBluetoothGlyph(rawValue: String) -> EQOutputDevice.BluetoothGlyphPreference { .resolved(rawValue: rawValue) }

    /// 播放页标题栏右侧辅助键（收藏、更多菜单等）的按钮样式。
    static let headerButtonStyleKey = "playerHeaderButtonStyle"

    static func headerButtonStyle(rawValue: String) -> NowPlayingHeaderButtonStyle {
        NowPlayingHeaderButtonStyle(rawValue: rawValue) ?? .plain
    }

    /// 逐字歌词正在唱的字是否带柔光（仅深色外观生效，默认开）。
    static let lyricsSyllableGlowKey = "playerLyricsSyllableGlow"
    static let lyricsSyllableGlowByDefault = true

    /// 进度条与音量条填充段不透明度（安全下限 0.35，默认 1.0）。
    static let progressOpacityKey = "playerProgressOpacity"
    static let progressOpacityByDefault = PlayerTrackOpacityPolicy.defaultOpacity
    static let volumeOpacityKey = "playerVolumeOpacity"
    static let volumeOpacityByDefault = PlayerTrackOpacityPolicy.defaultOpacity

    /// 播放页音频信息标签的外观、前缀图标、档位字、按档位着色与副段内容（规格 / 均衡器 / 隐藏）及独立均衡器标签开关。
    /// 图标默认显示（12-11 起）；没动过的人跟着新默认值，自己关过的存着 false，照旧关着。
    static let audioInfoTagStyleKey = "playerAudioInfoTagStyle"
    static let audioInfoShowsSymbolKey = "playerAudioInfoShowsSymbol"
    static let audioInfoShowsSymbolByDefault = true
    static let audioInfoShowsTierKey = "playerAudioInfoShowsTier"
    static let audioInfoShowsTierByDefault = true
    static let audioInfoTierColorsKey = "playerAudioInfoTierColors"
    static let audioInfoTierColorsByDefault = false
    static let audioInfoDetailModeKey = "playerAudioInfoDetailMode"
    static let audioInfoShowsEqualizerKey = "playerAudioInfoShowsEqualizer"
    static let audioInfoShowsEqualizerByDefault = false
    /// 播放页歌名下面那一行带不带专辑名(#338、#101):专辑名长的时候那一行总被截断、滚动。关掉后只写艺人,
    /// 点开那一行的菜单里照样能去专辑。只管音乐;有声书、播客那一行的书名、节目名照旧。
    static let showsAlbumInSubtitleKey = "primuse.player.showsAlbumInSubtitle"
    static let showsAlbumInSubtitleByDefault = true
    /// 播放页顶上那根下拉把手画不画。关掉只是不画，位置照旧留着，往下拉照样收起播放页。只有 iPhone、iPad
    /// 的播放页有它。键名不带点号(见 #344 的教训)。
    static let hidesGrabberKey = "playerHidesGrabber"
    static let hidesGrabberByDefault = false
    /// 音量条的画法(`NowPlayingVolumeBarStyle` 的原始值,#338):系统样式带圆钮,或者和进度条同一种画法。
    static let volumeBarStyleKey = "primuse.player.volumeBarStyle"
    static let volumeThicknessKey = "playerVolumeThickness"

    static func volumeBarStyle(rawValue: String) -> NowPlayingVolumeBarStyle {
        NowPlayingVolumeBarStyle(rawValue: rawValue) ?? .system
    }
    /// 竖屏播放页封面模式在进度条上面显示正在唱的那一句(#69、#318)。
    static let showsArtworkLyricsKey = "primuse.player.showsArtworkLyrics"
    static let showsArtworkLyricsByDefault = false
    /// 封面下的歌词放几行(`NowPlayingArtworkLyricsLines` 的原始值)与字号倍数(`.callout` 为 1)。
    static let artworkLyricsLinesKey = "primuse.player.artworkLyricsLines"
    static let artworkLyricsFontScaleKey = "primuse.player.artworkLyricsFontScale"
    static let artworkLyricsFontScaleByDefault = 1.0
    static let artworkLyricsFontScaleRange: ClosedRange<Double> = 0.8...1.8

    static func artworkLyricsLines(rawValue: String) -> NowPlayingArtworkLyricsLines {
        NowPlayingArtworkLyricsLines(rawValue: rawValue) ?? .one
    }

    static func artworkLyricsFontScale(_ value: Double) -> Double {
        guard value.isFinite else { return artworkLyricsFontScaleByDefault }
        return min(max(value, artworkLyricsFontScaleRange.lowerBound), artworkLyricsFontScaleRange.upperBound)
    }
    /// 播放页底部那行的音频信息档位(`NowPlayingAudioInfoMode` 的原始值)。
    static let audioInfoModeKey = "primuse.player.audioInfoMode"
    static let showsReplayGainBadgeKey = "primuse.player.showsReplayGainBadge"
    static let showsReplayGainBadgeByDefault = true
    /// iPhone 沿用原来只给无损以上标音质的做法;Mac 播放页一直都显示规格,默认始终。
    static var audioInfoModeByDefault: NowPlayingAudioInfoMode {
        #if os(macOS)
        return .always
        #else
        return .nonStandardOnly
        #endif
    }

    static func audioInfoMode(rawValue: String) -> NowPlayingAudioInfoMode {
        .resolved(rawValue: rawValue, fallback: audioInfoModeByDefault)
    }
    static let lyricsAlignmentKey = "primuse.player.lyricsAlignment"
    /// 歌词的字体(`PlayerTextFont` 的原始值,#332):歌词页、封面下的歌词、全屏效果、Mac 桌面歌词与歌词岛
    /// 都用它,译文、注音行也跟着换。随 iCloud 同步,电视也跟着这一份。
    static let lyricsFontKey = "primuse.player.lyricsFont"
    static let lyricsWeightKey = "playerLyricsWeight"
    static let lyricsColorModeKey = "primuse.player.lyricsColorMode"
    static let customLyricsColorHexKey = "primuse.player.customLyricsColorHex"
    static let gradientLyricsStartColorHexKey = "primuse.player.gradientLyricsStartColorHex"
    static let gradientLyricsEndColorHexKey = "primuse.player.gradientLyricsEndColorHex"
    static let blursInactiveLyricsKey = "primuse.player.blursInactiveLyrics"
    static let blursInactiveLyricsByDefault = false
    /// 歌词页换句时怎么滚(`PlayerLyricsMotion` 的原始值):整份歌词一起平滑滚动,或一行接一行像弹簧一样落位、
    /// 离当前句越远越淡越虚。随 iCloud 同步。
    static let lyricsMotionKey = "primuse.player.lyricsMotion"
    /// 旧版的「播放器界面保持屏幕常亮」。已并进「播放时屏幕常亮」（`ScreenIdleHoldMode`）：开着的在第一次
    /// 启动新版时迁移成一直常亮，之后不再读它。
    static let keepsScreenAwakeInPlayerKey = ScreenIdleHoldMode.legacyKeepsScreenAwakeKey
    static let keepsScreenAwakeInPlayerByDefault = false
    /// 「播放时屏幕常亮」的「仅在充电时」（iPhone / iPad），沿用原来的键。
    static let playerScreenWakeRequiresChargingKey = "primuse.player.screenWakeRequiresCharging"
    static let playerScreenWakeRequiresChargingByDefault = false
    static let tapLyricsToSeekKey = "primuse.player.tapLyricsToSeek"
    static let tapLyricsToSeekByDefault = true
    /// 点大封面切到歌词(有声书、播客是文字稿)。关掉后点封面不换页,只用歌词键切换(#348)。
    /// 键名不带点号(见 #344 的教训)。
    static let tapArtworkOpensLyricsKey = "playerTapArtworkOpensLyrics"
    static let tapArtworkOpensLyricsByDefault = true
    /// 两句歌词之间有长间奏时,在上一句下面显示三个随间奏进度点亮的点(#198 可以关掉)。
    static let showsLyricsInterludeKey = "primuse.player.showsLyricsInterlude"
    static let showsLyricsInterludeByDefault = true
    /// 提示点开着时,每段间奏都留一行、没轮到时淡淡地显示(#315 之前的样子);默认只在轮到时展开,
    /// 没轮到的不占位置。键名不带点号(见 #344 的教训)。
    static let showsLyricsInterludeAlwaysKey = "lyricsInterludeAlwaysVisible"
    static let showsLyricsInterludeAlwaysByDefault = false
    /// 有声书、播客的文字稿带逐字时间(本机转写的都带)时一个字一个字地亮;关掉后整句高亮,和整句字幕一样(#336/#345)。
    /// 键名不带点号(见 #344 的教训)。
    static let spokenWordTranscriptHighlightsWordsKey = "spokenWordTranscriptHighlightsWords"
    static let spokenWordTranscriptHighlightsWordsByDefault = true
    /// 拖动歌词时显示定位标尺（时间与从该句播放）。
    static let showsLyricsBrowseTimelineKey = "primuse.player.showsLyricsBrowseTimeline"
    static let showsLyricsBrowseTimelineByDefault = false
    /// 歌词最上面标出这份歌词从哪儿来(歌词文件、内嵌、音乐服务器、在线歌词源,#357)。
    /// 键名不带点号(见 #344 的教训)。
    static let showsLyricsSourceKey = "playerShowsLyricsSource"
    static let showsLyricsSourceByDefault = true
    static let simulatesWordLyricsKey = "playerSimulatesWordLyrics"
    static let simulatesWordLyricsByDefault = true

    /// 播放页控件(进度条、开着的随机与循环、功能块里的强调色)跟主题色,还是单色(#189)。
    static let controlTintKey = "primuse.player.controlTint"

    static func controlTint(rawValue: String) -> NowPlayingControlTint {
        NowPlayingControlTint(rawValue: rawValue) ?? .theme
    }

    /// 播放页进度条的画法(#69):胶囊条、波浪、细线加圆点。
    static let progressStyleKey = "primuse.player.progressStyle"
    static let progressThicknessKey = "playerProgressThickness"
    /// 进度条播放过的那段外面一圈同色的光晕(#319),三种画法都能叠。播放时亮,暂停时变淡。
    static let progressGlowKey = "primuse.player.progressGlow"
    static let progressGlowByDefault = false
    /// 有声书竖屏专版的进度条也照上面选的画法画(#320)。默认关:那套版式保留自己的细线加圆点,
    /// 只跟着换成波浪(#313)——默认画法是胶囊条,不能悄悄把所有人的书刊版式换掉。
    static let progressStyleAppliesToAudiobooksKey = "primuse.player.progressStyleAudiobooks"
    static let progressStyleAppliesToAudiobooksByDefault = false
    /// 进度条播放时的动效(`NowPlayingProgressMotion` 的原始值)。键名不带点号(见 #344 的教训)。
    static let progressMotionKey = "playerProgressMotion"
    /// 进度条播放过的那段用封面的几种颜色画成渐变,播放头那头是封面主色;「跟进度条一致」的音量条也跟着。
    /// 有声书墨黑 / 暖白版式保留自己的配色。键名不带点号。
    static let progressArtworkColorsKey = "playerProgressArtworkColors"
    static let progressArtworkColorsByDefault = false

    static func progressMotion(rawValue: String) -> NowPlayingProgressMotion {
        NowPlayingProgressMotion(rawValue: rawValue) ?? .none
    }

    static func progressUsesArtworkColors(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: progressArtworkColorsKey) as? Bool ?? progressArtworkColorsByDefault
    }

    /// 系统是浅色时播放页也用深色(像 Apple Music、播客那样),有声书走墨黑版式(#313)。默认跟随系统。
    static let alwaysDarkKey = "primuse.player.alwaysDark"
    static let alwaysDarkByDefault = false

    static func progressStyle(rawValue: String) -> NowPlayingProgressStyle {
        NowPlayingProgressStyle(rawValue: rawValue) ?? .standard
    }

    /// iPhone 竖屏播放页的大封面:卡片(圆角方图)或铺满(从屏幕顶端铺满整宽、下沿渐隐进背景)。
    /// 音乐、播客、电台各选各的(「播放页样式与按钮」右上角切到那一页);有声书的书封照旧是卡片。
    static let artworkStyleKey = "primuse.player.artworkStyle"
    static let podcastArtworkStyleKey = "primuse.player.artworkStyle.podcast"
    static let radioArtworkStyleKey = "primuse.player.artworkStyle.radio"
    /// 铺满封面时状态栏和把手那一截换成模糊的封面、往下渐渐清楚(#338)。音乐和播客共用,电台台标不做。
    static let fullBleedTopSofteningKey = "primuse.player.fullBleedTopSoftening"
    static let fullBleedTopSofteningByDefault = true
    static let fullBleedMiddleSofteningKey = "primuse.player.fullBleedMiddleSoftening"
    static let fullBleedMiddleSofteningByDefault = true

    static func artworkStyle(rawValue: String) -> NowPlayingArtworkStyle {
        NowPlayingArtworkStyle(rawValue: rawValue) ?? .card
    }

    static func artworkCardScale(_ scale: Double, style: String) -> Double {
        artworkStyle(rawValue: style) == .card ? NowPlayingArtworkCardSize.scale(scale) : 1
    }

    /// 播放页播放 / 暂停键与上一首 / 下一首的图标样式(「播放页样式与按钮」里挑)。这两个键是音乐的;
    /// 有声书、播客、电台的播放键各存一份,电台的上一台 / 下一台也单独一份,改一页不牵动别的页。
    /// 有声内容的快退、快进是秒数键,不换样子。
    static let playButtonStyleKey = "primuse.player.playButtonStyle"
    static let skipButtonStyleKey = "primuse.player.skipButtonStyle"
    static let audiobookPlayButtonStyleKey = "primuse.player.playButtonStyle.audiobook"
    static let podcastPlayButtonStyleKey = "primuse.player.playButtonStyle.podcast"
    static let radioPlayButtonStyleKey = "primuse.player.playButtonStyle.radio"
    static let radioSkipButtonStyleKey = "primuse.player.skipButtonStyle.radio"

    static func playButtonStyle(rawValue: String) -> NowPlayingPlayButtonStyle {
        NowPlayingPlayButtonStyle(rawValue: rawValue) ?? .filledCircle
    }

    static func skipButtonStyle(rawValue: String) -> NowPlayingSkipButtonStyle {
        NowPlayingSkipButtonStyle(rawValue: rawValue) ?? .standard
    }

    static let defaultCustomLyricsColorHex = "0A84FF"
    static let defaultGradientLyricsStartColorHex = "FF375F"
    static let defaultGradientLyricsEndColorHex = "AF52DE"

    static func normalizedLyricsColorHex(_ value: String, fallback: String) -> String {
        AppThemePreferences.normalizedHex(value, fallback: fallback)
    }

    static func tapLyricsToSeekIsEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: tapLyricsToSeekKey) as? Bool
            ?? tapLyricsToSeekByDefault
    }
}

extension NowPlayingAudioInfoMode {
    /// 设置里这一档的名字(本地化键)。
    var titleKey: String {
        switch self {
        case .off: "player_audio_info_off"
        case .nonStandardOnly: "player_audio_info_lossless_only"
        case .always: "player_audio_info_always"
        }
    }
}

extension NowPlayingAudioTagStyle {
    var titleKey: String {
        switch self {
        case .outlined: "player_audio_info_style_outlined"
        case .filled: "player_audio_info_style_filled"
        case .capsule: "player_audio_info_style_capsule"
        case .gradient: "player_audio_info_style_gradient"
        case .plain: "player_audio_info_style_plain"
        }
    }
}

extension NowPlayingAudioInfoDetailMode {
    var titleKey: String {
        switch self {
        case .specs: "player_audio_info_detail_specs"
        case .equalizer: "player_audio_info_detail_equalizer"
        case .hidden: "player_audio_info_detail_hidden"
        }
    }
}

extension EQOutputDevice.BluetoothGlyphPreference {
    var titleKey: String {
        switch self {
        case .automatic: "player_airplay_bluetooth_glyph_auto"
        case .earbuds: "player_airplay_bluetooth_glyph_earbuds"
        case .headphones: "player_airplay_bluetooth_glyph_headphones"
        case .speaker: "player_airplay_bluetooth_glyph_speaker"
        }
    }
}

/// 播放页标题行右侧辅助按钮（收藏、更多等）的外观样式。
enum NowPlayingHeaderButtonStyle: String, CaseIterable, Sendable {
    /// 默认裸图标，无底板。
    case plain
    /// 柔和半透明圆底，选中态轻染主题/红心色。
    case tintedCircle
    /// 自适应玻璃圆底（与横屏/全屏玻璃键同一套视觉语言）。
    case glassCircle

    var titleKey: String {
        switch self {
        case .plain: "player_header_button_style_plain"
        case .tintedCircle: "player_header_button_style_tinted_circle"
        case .glassCircle: "player_header_button_style_glass_circle"
        }
    }
}

enum PlayerLyricsColorMode: String, CaseIterable, Identifiable {
    case defaultColor = "default"
    case custom
    case gradient
    /// 跟正在播放的封面走，换歌跟着换。
    case artwork

    static let defaultValue = PlayerLyricsColorMode.defaultColor

    /// 存着的那一档;没存过或认不出来时是默认。
    static func stored(in defaults: UserDefaults = .standard) -> PlayerLyricsColorMode {
        defaults.string(forKey: PlayerAppearancePreferences.lyricsColorModeKey)
            .flatMap(PlayerLyricsColorMode.init(rawValue:)) ?? .defaultValue
    }

    var id: String { rawValue }

    var localizedTitle: LocalizedStringKey {
        switch self {
        case .defaultColor:
            "player_lyrics_color_default"
        case .custom:
            "player_lyrics_color_custom"
        case .gradient:
            "player_lyrics_color_gradient"
        case .artwork:
            "player_lyrics_color_artwork"
        }
    }
}

/// 正在播放的封面的代表色，给「封面取色」的歌词用。各窗口的根视图按当前封面注入，
/// 没有封面、封面没有彩色时不注入，歌词用默认颜色。
struct PlayerLyricsArtworkTint: Equatable, Sendable {
    var red: Double
    var green: Double
    var blue: Double

    init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init?(_ color: Color) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        #if os(macOS)
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        rgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        #else
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        #endif
        self.init(red: Double(r), green: Double(g), blue: Double(b))
    }

    /// 电视的封面调色板记的是十六进制色值。
    init?(hex: String?) {
        guard let hex else { return nil }
        let digits = AppThemePreferences.normalizedHex(hex, fallback: "")
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    /// 歌词要用的颜色：色相跟封面，明暗按文字所在的底调到读得清（规则见 `LyricsArtworkTintPolicy`）。
    /// `onDarkBackdrop` 为真时（默认歌词是浅色字）提亮，否则压暗。封面接近黑白灰时返回空，歌词用默认颜色。
    func lyricColor(onDarkBackdrop: Bool) -> Color? {
        let artwork = LyricsArtworkTintPolicy.RGB(red: red, green: green, blue: blue)
        guard let lyric = LyricsArtworkTintPolicy.lyricColor(for: artwork, onDarkBackdrop: onDarkBackdrop) else {
            return nil
        }
        return Color(.sRGB, red: lyric.red, green: lyric.green, blue: lyric.blue)
    }
}

private struct PlayerLyricsArtworkTintKey: EnvironmentKey {
    static let defaultValue: PlayerLyricsArtworkTint? = nil
}

extension EnvironmentValues {
    var playerLyricsArtworkTint: PlayerLyricsArtworkTint? {
        get { self[PlayerLyricsArtworkTintKey.self] }
        set { self[PlayerLyricsArtworkTintKey.self] = newValue }
    }
}

/// 各平台共用歌词颜色存储与解析，保留默认外观和文字方向。
struct PlayerLyricsColors: DynamicProperty {
    @AppStorage(PlayerAppearancePreferences.lyricsColorModeKey)
    var modeRawValue = PlayerLyricsColorMode.defaultValue.rawValue
    @AppStorage(PlayerAppearancePreferences.customLyricsColorHexKey)
    var customHex = PlayerAppearancePreferences.defaultCustomLyricsColorHex
    @AppStorage(PlayerAppearancePreferences.gradientLyricsStartColorHexKey)
    var startHex = PlayerAppearancePreferences.defaultGradientLyricsStartColorHex
    @AppStorage(PlayerAppearancePreferences.gradientLyricsEndColorHexKey)
    var endHex = PlayerAppearancePreferences.defaultGradientLyricsEndColorHex
    @Environment(\.playerLyricsArtworkTint) private var artworkTint

    static let keys = [
        PlayerAppearancePreferences.lyricsColorModeKey,
        PlayerAppearancePreferences.customLyricsColorHexKey,
        PlayerAppearancePreferences.gradientLyricsStartColorHexKey,
        PlayerAppearancePreferences.gradientLyricsEndColorHexKey,
    ]

    var mode: PlayerLyricsColorMode {
        PlayerLyricsColorMode(rawValue: modeRawValue) ?? .defaultValue
    }

    func style(
        defaultColor: Color,
        isActive: Bool = true,
        opacity: Double = 1,
        layoutDirection: LayoutDirection = .leftToRight
    ) -> AnyShapeStyle {
        let opacity = min(max(opacity, 0), 1)
        guard isActive else { return AnyShapeStyle(defaultColor.opacity(opacity)) }
        return style(for: mode, defaultColor: defaultColor, opacity: opacity, layoutDirection: layoutDirection)
    }

    /// 某一档颜色画出来的样子(不看现在选的是哪一档):设置里每一档的名字就用它写。
    func style(
        for mode: PlayerLyricsColorMode,
        defaultColor: Color,
        opacity: Double = 1,
        layoutDirection: LayoutDirection = .leftToRight
    ) -> AnyShapeStyle {
        switch mode {
        case .defaultColor:
            return AnyShapeStyle(defaultColor.opacity(opacity))
        case .custom:
            return AnyShapeStyle(Self.color(customHex, fallback: PlayerAppearancePreferences.defaultCustomLyricsColorHex).opacity(opacity))
        case .gradient:
            return AnyShapeStyle(LinearGradient(
                colors: [
                    Self.color(startHex, fallback: PlayerAppearancePreferences.defaultGradientLyricsStartColorHex).opacity(opacity),
                    Self.color(endHex, fallback: PlayerAppearancePreferences.defaultGradientLyricsEndColorHex).opacity(opacity),
                ],
                startPoint: layoutDirection == .rightToLeft ? .trailing : .leading,
                endPoint: layoutDirection == .rightToLeft ? .leading : .trailing
            ))
        case .artwork:
            let onDarkBackdrop = Self.isLight(defaultColor)
            let color = artworkTint?.lyricColor(onDarkBackdrop: onDarkBackdrop) ?? defaultColor
            return AnyShapeStyle(color.opacity(opacity))
        }
    }

    /// 默认歌词颜色是不是浅色字 —— 是的话文字压在深色底上。读不出来时按浅色字算（播放页多数是深底）。
    private static func isLight(_ color: Color) -> Bool {
        guard let rgb = PlayerLyricsArtworkTint(color) else { return true }
        return 0.299 * rgb.red + 0.587 * rgb.green + 0.114 * rgb.blue >= 0.5
    }

    static func color(_ hex: String, fallback: String) -> Color {
        Color(hex: PlayerAppearancePreferences.normalizedLyricsColorHex(hex, fallback: fallback))
    }

    #if os(macOS)
    static func binding(_ storage: Binding<String>, fallback: String) -> Binding<Color> {
        Binding(
            get: { color(storage.wrappedValue, fallback: fallback) },
            set: { value in
                guard let rgb = NSColor(value).usingColorSpace(.sRGB) else { return }
                storage.wrappedValue = String(
                    format: "%02X%02X%02X",
                    Int((min(max(rgb.redComponent, 0), 1) * 255).rounded()),
                    Int((min(max(rgb.greenComponent, 0), 1) * 255).rounded()),
                    Int((min(max(rgb.blueComponent, 0), 1) * 255).rounded())
                )
            }
        )
    }
    #endif
}

/// 一行歌词按「当前歌词颜色」上色：`isActive` 时用设置里选的颜色，否则照旧是 `defaultColor`。
/// 颜色设置只在这一层读，设置变了只重画这一行，不牵动外面整页。
struct CurrentLyricColorModifier: ViewModifier {
    let defaultColor: Color
    let isActive: Bool
    private var colors = PlayerLyricsColors()
    @Environment(\.layoutDirection) private var layoutDirection

    init(defaultColor: Color, isActive: Bool) {
        self.defaultColor = defaultColor
        self.isActive = isActive
    }

    func body(content: Content) -> some View {
        content.foregroundStyle(colors.style(
            defaultColor: defaultColor,
            isActive: isActive,
            layoutDirection: layoutDirection
        ))
    }
}

extension View {
    /// 当前歌词那一行跟「当前歌词颜色」走，别的行照旧用 `defaultColor`。
    func currentLyricColor(_ defaultColor: Color, isActive: Bool = true) -> some View {
        modifier(CurrentLyricColorModifier(defaultColor: defaultColor, isActive: isActive))
    }
}

/// 歌词页换句时的滚动方式。
enum PlayerLyricsMotion: String, CaseIterable, Identifiable {
    /// 整份歌词一起平滑滚到下一句(一直以来的做法)。
    case standard
    /// 一行接一行跟上来、像弹簧一样落位,离当前句越远越淡越虚(`LyricCascadeMotionPolicy`)。
    case cascade
    case pulse

    static let defaultValue = PlayerLyricsMotion.standard

    var id: String { rawValue }

    var localizedTitle: LocalizedStringKey {
        switch self {
        case .standard: "player_lyrics_motion_standard"
        case .cascade: "player_lyrics_motion_cascade"
        case .pulse: "player_lyrics_motion_pulse"
        }
    }
}

enum PlayerLyricsAlignment: String, CaseIterable, Identifiable {
    case leading
    case center
    case trailing

    static let defaultValue = PlayerLyricsAlignment.leading

    var id: String { rawValue }

    var localizedTitle: LocalizedStringKey {
        switch self {
        case .leading:
            "player_lyrics_alignment_left"
        case .center:
            "player_lyrics_alignment_center"
        case .trailing:
            "player_lyrics_alignment_right"
        }
    }

    var horizontalAlignment: HorizontalAlignment {
        switch self {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    var frameAlignment: Alignment {
        switch self {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    var textAlignment: TextAlignment {
        switch self {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    func scaleAnchor(in layoutDirection: LayoutDirection) -> UnitPoint {
        let isRightToLeft = layoutDirection == .rightToLeft
        switch self {
        case .leading:
            return UnitPoint(x: isRightToLeft ? 1 : 0, y: 0.5)
        case .center:
            return .center
        case .trailing:
            return UnitPoint(x: isRightToLeft ? 0 : 1, y: 0.5)
        }
    }
}

/// 播放页控件的颜色。单色时深色外观下是白色、浅色外观下是黑色,配「流动色彩」这类花背景不抢色;
/// 只管 iPhone / iPad 播放页,有声书那两套版面保留自己的配色,全局的主题色不受影响。
enum NowPlayingControlTint: String, CaseIterable, Sendable {
    case theme
    case monochrome

    var titleKey: String {
        switch self {
        case .theme: "player_control_tint_theme"
        case .monochrome: "player_control_tint_monochrome"
        }
    }
}

/// 播放页进度条的画法。iPhone / iPad 与 Mac 的播放页用它;全屏效果、卡拉OK、有声书竖版各有自己的样子。
enum NowPlayingProgressStyle: String, CaseIterable, Sendable {
    /// 一直以来的胶囊条。
    case standard
    /// 播放过的那段是一条缓缓流动的波浪,暂停时抚平成直线。
    case wave
    /// 细线,播放头上一个圆点。
    case dot

    var titleKey: String {
        switch self {
        case .standard: "player_progress_style_standard"
        case .wave: "player_progress_style_wave"
        case .dot: "player_progress_style_dot"
        }
    }
}

/// 播放页进度条播放时的动效。三种画法都能叠,也能和发光、封面取色一起开;暂停、拖动、
/// 「减弱动态效果」、低电量模式时停住。动画交给合成层跑,不逐帧重画播放页。
enum NowPlayingProgressMotion: String, CaseIterable, Sendable {
    case none
    /// 水流:播放过的那段里一道道柔光朝播放头流过去,像管子里流动的水面反光。
    case flow
    /// 呼吸:播放过的那段连同外面一圈光慢慢亮起、收淡。
    case breathe

    var titleKey: String {
        switch self {
        case .none: "player_progress_motion_none"
        case .flow: "player_progress_motion_flow"
        case .breathe: "player_progress_motion_breathe"
        }
    }
}

/// 播放页音量条的画法(#338)。iPhone / iPad 播放页用;Mac 播放页的音量条另有一套,不跟。
enum NowPlayingVolumeBarStyle: String, CaseIterable, Sendable {
    /// 一直以来的系统样式:细轨道加圆钮。
    case system
    /// 和进度条同一种画法:胶囊条、波浪或细线加圆点,发光也跟进度条的开关。
    case matchesProgress

    var titleKey: String {
        switch self {
        case .system: "player_volume_style_system"
        case .matchesProgress: "player_volume_style_matches_progress"
        }
    }
}

enum NowPlayingArtworkStyle: String, CaseIterable, Sendable {
    /// 一直以来的圆角方图,带阴影,暂停时缩小一点。
    case card
    /// 从屏幕顶端铺满整宽,直角,下沿渐隐进播放页背景。
    case fullBleed

    var titleKey: String {
        switch self {
        case .card: "player_artwork_style_card"
        case .fullBleed: "player_artwork_style_full_bleed"
        }
    }
}

/// 封面下的歌词放几行。默认一行(#318:进度条上面只放正在唱的那一句);「自动」按歌名与进度条之间
/// 剩下的高度能放几行放几行,关掉音量条、调小字号都会多出几行。
enum NowPlayingArtworkLyricsLines: String, CaseIterable, Sendable {
    case one
    case two
    case three
    case fill

    var titleKey: String {
        switch self {
        case .one: "player_artwork_lyrics_lines_one"
        case .two: "player_artwork_lyrics_lines_two"
        case .three: "player_artwork_lyrics_lines_three"
        case .fill: "player_artwork_lyrics_lines_fill"
        }
    }

    /// 定好的行数;`fill` 由版面按分到的高度算。
    var fixedCount: Int? {
        switch self {
        case .one: 1
        case .two: 2
        case .three: 3
        case .fill: nil
        }
    }
}

/// 播放页播放 / 暂停键的样子。iPhone / iPad 的音乐、有声书、播客、电台播放页(竖屏、手机横屏、iPad 横屏、
/// 原生全屏底部那一排)共用这一个选择(#329);有声书墨黑 / 暖白里选实心圆时仍是设计稿那颗圆。
enum NowPlayingPlayButtonStyle: String, CaseIterable, Sendable {
    /// 一直以来的实心圆,三角在圆里挖空。
    case filledCircle
    /// 只有三角 / 两竖,不带框。
    case plain
    /// 细圆圈里一个三角。
    case outlinedCircle
    /// 实心圆角方块,三角挖空。
    case filledSquare
    /// 不带框,三角 / 两竖撑满整颗键,比「无框」大一圈,上一首 / 下一首跟着放大(#338)。
    case largePlain

    var titleKey: String {
        switch self {
        case .filledCircle: "player_play_style_filled_circle"
        case .plain: "player_play_style_plain"
        case .outlinedCircle: "player_play_style_outlined_circle"
        case .filledSquare: "player_play_style_filled_square"
        case .largePlain: "player_play_style_large_plain"
        }
    }
}

/// 播放页上一首 / 下一首的样子。音乐的这两颗和电台的上一台 / 下一台跟着换;有声内容那两颗是快退 / 快进秒数,不跟着换。
enum NowPlayingSkipButtonStyle: String, CaseIterable, Sendable {
    /// 一直以来的双三角。
    case standard
    /// 双三角放大加粗。
    case bold
    /// 双三角带一道竖线(跳到上一首 / 下一首的老写法)。
    case track
    /// 实心圆里的双三角。
    case filledCircle
    /// 细圆圈里的双三角。
    case outlinedCircle

    var titleKey: String {
        switch self {
        case .standard: "player_skip_style_standard"
        case .bold: "player_skip_style_bold"
        case .track: "player_skip_style_track"
        case .filledCircle: "player_skip_style_filled_circle"
        case .outlinedCircle: "player_skip_style_outlined_circle"
        }
    }

    func symbol(forward: Bool) -> String {
        switch self {
        case .standard, .bold: forward ? "forward.fill" : "backward.fill"
        case .track: forward ? "forward.end.fill" : "backward.end.fill"
        case .filledCircle: forward ? "forward.circle.fill" : "backward.circle.fill"
        case .outlinedCircle: forward ? "forward.circle" : "backward.circle"
        }
    }

    /// 压在自己的玻璃胶囊里时(浮起来的原生全屏底排)用的字形:胶囊已经是框,圆底、圆圈两种换成不带圆的。
    func glyphSymbol(forward: Bool) -> String {
        switch self {
        case .standard, .bold, .filledCircle, .outlinedCircle: forward ? "forward.fill" : "backward.fill"
        case .track: forward ? "forward.end.fill" : "backward.end.fill"
        }
    }
}

/// 封面能给底色上色的地方用什么颜色:取封面,或者自己挑的一个颜色。
enum BackdropColorSource: String, CaseIterable, Sendable {
    case artwork
    case custom

    static let defaultValue = BackdropColorSource.artwork

    var titleKey: String {
        switch self {
        case .artwork: "backdrop_color_source_artwork"
        case .custom: "backdrop_color_source_custom"
        }
    }
}

/// 播放页背景的颜色三选一。「主题色」就是原来关掉「封面氛围」的样子,存储照旧是那个开关,
/// 「自定义颜色」另存一个开关和色值,开着时盖过前两种。
enum AmbientColorChoice: String, CaseIterable, Sendable {
    case artwork
    case theme
    case custom

    var titleKey: String {
        switch self {
        case .artwork: "backdrop_color_source_artwork"
        case .theme: "backdrop_color_source_theme"
        case .custom: "backdrop_color_source_custom"
        }
    }
}

enum AppThemeColorMode: String, CaseIterable, Sendable {
    case automatic = "auto"
    case fixed
}

/// 三端共用的主题偏好键与色板。主题色来源与播放背景的封面氛围分别保存：
/// 自动主题色负责控件强调色，封面氛围开关负责播放背景，两者可以独立使用。
enum AppThemePreferences {
    struct Swatch: Identifiable, Equatable, Sendable {
        /// 大写、无 `#` 的 RRGGBB，同时作为稳定存储值。
        let id: String
        let localizationKey: String
    }

    static let accentHexKey = "primuse.theme.fixedColorHex"
    static let colorModeKey = "primuse.theme.colorMode"
    static let coverDrivenAmbientKey = "primuse.theme.coverDrivenAmbient"
    static let ambientStrengthKey = "primuse.theme.ambientStrength"
    static let iOSAppearanceKey = "primuse.appearance"

    /// 「品红」:Primuse 图标的颜色,也是新装默认色。浅色外观用压深一档的 D6176F(白底上
    /// 5:1),深色外观用图标上的 EF1A7F(黑底上 5.1:1,压白字也还有 4.1:1)。存储值是浅色那档。
    static let brandHex = "D6176F"
    static let brandDarkHex = "EF1A7F"

    static let defaultAccentHex = brandHex
    static let defaultColorMode = AppThemeColorMode.automatic
    static let defaultCoverDrivenAmbient = true
    static let defaultAmbientStrength = 0.70

    /// 播放页背景(色场、流动色彩、Mesh、律动的底色)改用自己挑的颜色。开着时盖过「封面氛围」;
    /// 色值是大写、无 `#` 的 RRGGBB。键名不带点号(见 #344 的教训)。
    static let customAmbientEnabledKey = "playerBackdropUsesCustomColor"
    static let customAmbientHexKey = "playerBackdropCustomColorHex"
    /// 资料库详情页(专辑、流派、艺人,打开了染色的歌单)整页底色的来源(`BackdropColorSource` 的原始值)与自定义色值。
    static let detailTintSourceKey = "libraryDetailTintSource"
    static let detailCustomColorHexKey = "libraryDetailCustomColorHex"
    /// 第一次切到「自定义颜色」时的颜色:色板里的靛蓝,深底上压白字也清楚。
    static let defaultCustomBackdropHex = "5E5CE6"

    /// 播放页背景用的颜色:取封面、用主题色(原来关掉「封面氛围」时的样子)、或者自己挑的颜色。
    static func ambientColorChoice(in defaults: UserDefaults = .standard) -> AmbientColorChoice {
        if defaults.bool(forKey: customAmbientEnabledKey) { return .custom }
        let followsCover = defaults.object(forKey: coverDrivenAmbientKey) as? Bool ?? defaultCoverDrivenAmbient
        return followsCover ? .artwork : .theme
    }

    /// 选了自定义背景色时的那个颜色;没选时为 nil。
    static func customAmbientHex(in defaults: UserDefaults = .standard) -> String? {
        guard defaults.bool(forKey: customAmbientEnabledKey) else { return nil }
        return normalizedHex(defaults.string(forKey: customAmbientHexKey) ?? "", fallback: defaultCustomBackdropHex)
    }

    /// 详情页底色:取封面时为 nil,选了自定义颜色时是那个颜色。
    static func detailCustomColor(source rawValue: String, hex: String) -> Color? {
        guard BackdropColorSource(rawValue: rawValue) == .custom else { return nil }
        return Color(hex: normalizedHex(hex, fallback: defaultCustomBackdropHex))
    }

    /// 存下来的自定义色值换成背景代表色用的 sRGB 分量。
    static func liquidColor(hex: String) -> LiquidBackdropColor {
        let digits = normalizedHex(hex, fallback: defaultCustomBackdropHex)
        let value = UInt32(digits, radix: 16) ?? 0
        return LiquidBackdropColor(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    /// 取色器选出来的颜色存成 RRGGBB。
    static func hex(from color: Color) -> String {
        let resolved = color.resolve(in: EnvironmentValues())
        func channel(_ value: Float) -> Int { Int((min(max(Double(value), 0), 1) * 255).rounded()) }
        return String(format: "%02X%02X%02X", channel(resolved.red), channel(resolved.green), channel(resolved.blue))
    }

    static let swatches: [Swatch] = [
        Swatch(id: brandHex, localizationKey: "theme_color_magenta"),
        Swatch(id: "147D8A", localizationKey: "theme_color_teal"),
        Swatch(id: "2AAA8A", localizationKey: "theme_color_turquoise"),
        Swatch(id: "1F8A5B", localizationKey: "theme_color_forest"),
        Swatch(id: "0A84FF", localizationKey: "theme_color_blue"),
        Swatch(id: "5E5CE6", localizationKey: "theme_color_indigo"),
        Swatch(id: "AF52DE", localizationKey: "theme_color_purple"),
        Swatch(id: "FF2D55", localizationKey: "theme_color_rose"),
        Swatch(id: "E8453C", localizationKey: "theme_color_red"),
        Swatch(id: "C96442", localizationKey: "theme_color_terracotta"),
        Swatch(id: "FF9500", localizationKey: "theme_color_orange"),
        Swatch(id: "D4A017", localizationKey: "theme_color_amber"),
        Swatch(id: "5E6B87", localizationKey: "theme_color_slate"),
        Swatch(id: monochromeHex, localizationKey: "theme_color_white"),
    ]

    /// 「白色」(#189):深色外观下是纯白,浅色外观下换成近黑,不然按钮、勾选在白底上看不见。
    /// 目前只在 iPhone / iPad 的色板里出现:Mac 与 Apple TV 的品牌色另有一套推导(电视会把
    /// 饱和度抬到 0.28 以上,白色会变成偏红),没验证之前不放。主题色不跨设备同步。
    static let monochromeHex = "FFFFFF"

    static func isMonochrome(_ hex: String) -> Bool {
        normalizedHex(hex) == monochromeHex
    }

    /// Mac 与 Apple TV 色板里列哪些。
    static var swatchesWithoutMonochrome: [Swatch] {
        swatches.filter { !isMonochrome($0.id) }
    }

    /// 存下来的固定主题色变成颜色;「白色」与「品红」随深浅外观换。
    static func themeColor(hex: String) -> Color {
        let normalized = normalizedHex(hex)
        if normalized == brandHex {
            return adaptiveColor(light: Color(hex: brandHex), dark: Color(hex: brandDarkHex))
        }
        guard isMonochrome(normalized) else { return Color(hex: normalized) }
        #if canImport(UIKit)
        return Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? .white : UIColor(white: 0.11, alpha: 1)
        })
        #else
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? .white
                : NSColor(white: 0.11, alpha: 1)
        })
        #endif
    }

    /// 浅色、深色外观各用一档的颜色。闭包在 SwiftUI 的后台渲染线程上解析,不能带主线程隔离。
    static func adaptiveColor(light: Color, dark: Color) -> Color {
        #if canImport(UIKit)
        let lightColor = UIColor(light)
        let darkColor = UIColor(dark)
        return Color(uiColor: UIColor { @Sendable traits in
            traits.userInterfaceStyle == .dark ? darkColor : lightColor
        })
        #else
        let lightColor = NSColor(light)
        let darkColor = NSColor(dark)
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? darkColor : lightColor
        })
        #endif
    }

    static func normalizedHex(_ value: String, fallback: String = defaultAccentHex) -> String {
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        return isValidHex(normalized) ? normalized : fallback
    }

    static func isValidHex(_ value: String) -> Bool {
        value.count == 6 && value.allSatisfy(\.isHexDigit)
    }

    static func normalizedAmbientStrength(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }

    static func colorMode(in defaults: UserDefaults = .standard) -> AppThemeColorMode {
        if let rawValue = defaults.string(forKey: colorModeKey),
           let mode = AppThemeColorMode(rawValue: rawValue) {
            return mode
        }

        // 兼容短暂使用“固定主题色 + 封面氛围”模型的版本：没有旧模式值时，
        // 用封面氛围偏好推断一次，避免升级后无故改变用户看到的颜色来源。
        if let coverDriven = defaults.object(forKey: coverDrivenAmbientKey) as? Bool {
            return coverDriven ? .automatic : .fixed
        }
        return defaultColorMode
    }
}

struct AmbientLightOverlay: Equatable, Sendable {
    let topOpacity: Double
    let bottomOpacity: Double
}

enum AmbientLightOverlayPolicy {
    static func resolve(
        hasArtworkTheme: Bool,
        usesIncreasedContrast: Bool,
        strength: Double
    ) -> AmbientLightOverlay {
        guard hasArtworkTheme else {
            return usesIncreasedContrast
                ? AmbientLightOverlay(topOpacity: 0.52, bottomOpacity: 0.38)
                : AmbientLightOverlay(topOpacity: 0.38, bottomOpacity: 0.22)
        }

        let value = AppThemePreferences.normalizedAmbientStrength(strength)
        let neutral = usesIncreasedContrast
            ? AmbientLightOverlay(topOpacity: 0.52, bottomOpacity: 0.38)
            : AmbientLightOverlay(topOpacity: 0.38, bottomOpacity: 0.22)
        let defaultAppearance = usesIncreasedContrast
            ? AmbientLightOverlay(topOpacity: 0.34, bottomOpacity: 0.20)
            : AmbientLightOverlay(topOpacity: 0.24, bottomOpacity: 0.10)
        let vivid = usesIncreasedContrast
            ? AmbientLightOverlay(topOpacity: 0.22, bottomOpacity: 0.10)
            : AmbientLightOverlay(topOpacity: 0.10, bottomOpacity: 0.02)
        let defaultStrength = AppThemePreferences.defaultAmbientStrength

        if value <= defaultStrength {
            return interpolate(
                from: neutral,
                to: defaultAppearance,
                progress: value / defaultStrength
            )
        }
        return interpolate(
            from: defaultAppearance,
            to: vivid,
            progress: (value - defaultStrength) / (1 - defaultStrength)
        )
    }

    private static func interpolate(
        from start: AmbientLightOverlay,
        to end: AmbientLightOverlay,
        progress: Double
    ) -> AmbientLightOverlay {
        let value = min(max(progress, 0), 1)
        return AmbientLightOverlay(
            topOpacity: start.topOpacity + (end.topOpacity - start.topOpacity) * value,
            bottomOpacity: start.bottomOpacity + (end.bottomOpacity - start.bottomOpacity) * value
        )
    }
}

/// 用户可选择的沉浸画面。名称描述效果机制，不再暴露设计稿编号。
enum ImmersiveEffectScene: Sendable {
    case coverGallery
    case vinylDeck
    case flowingLines
    case auroraVeil
    case radialPulse
    case spectrumHorizon
    case particleBloom
    case albumFlow
    case chladniPlate
    case fireflySync
    case flyBrain
    case kineticLyrics
    case watercolorStorybook
    case watercolorTheater
}

/// 保留控制层语义，便于三端共用同一套容器。
enum ImmersiveEffectChromeFamily: Sendable {
    case standard
    case deck
    case lyrics
    case spectrum
    case showcase
}

enum ImmersiveLyricsOverlayKind: Sendable {
    case none
    case singleLine
    case stage
}

enum FullscreenEffectCollection: Int, CaseIterable, Identifiable, Sendable {
    case native
    case coverReactive
    case sceneMotion
    case audioReactive

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .native:
            PMString("fullscreen_effect_collection_native")
        case .coverReactive:
            PMString("fullscreen_effect_collection_cover_reactive")
        case .sceneMotion:
            PMString("fullscreen_effect_collection_scene_motion")
        case .audioReactive:
            PMString("fullscreen_effect_collection_audio_reactive")
        }
    }

    var effects: [FullscreenPlayerEffect] {
        FullscreenPlayerEffect.allCases.filter { $0.collection == self }
    }
}

/// 三端共享的全屏效果目录。原生播放器保持默认，其余每项对应一种实际渲染机制。
/// 新增效果追加在末尾，保证 macOS 数字快捷键与既有顺序一致。
enum FullscreenPlayerEffect: CaseIterable, Identifiable, Sendable {
    case native
    case coverGallery
    case flowingLines
    case radialPulse
    case vinylDeck
    case auroraVeil
    case spectrumHorizon
    case particleBloom
    /// 封面流(#191): 唱片架。正在播的这首从架子里抽出来正对着人, 播放队列里前后的歌竖插在两边只露书脊;
    /// 左右拨动只是浏览, 选中那张才换歌。
    /// 存储值不用 "coverFlow" —— 那是旧版封面墙留下的别名, 升级用户存的就是它。
    case albumFlow
    /// 克拉尼沙画：振动金属板上的细沙随频谱重心与响度排出不同的节线花纹。
    case chladniPlate
    /// 萤火同步：草地上的萤火虫各闪各的，节拍越稳越会慢慢对上，最后整片一齐闪。
    case fireflySync
    /// 神经共鸣：真实果蝇大脑听觉通路的全息投影，声音沿真实接线一级级点亮。
    case flyBrain
    /// 动态歌词：一次一句压在画面正中，字一个个弹上来、唱到就亮起，上一句往上飘走。只用专辑色，不读频谱。
    case kineticLyrics
    /// 水彩绘本：暖色纸面上晕开几团封面色的水彩，封面像绘本里的一幅画，墨线一秒换十二笔微微抖动，
    /// 有频谱时封面跟着鼓点弹一下、旁边冒出小涂鸦；歌词写在一条水彩带上。浅色画面。
    case watercolorStorybook
    /// 水彩小剧场：水彩手绘 MV 的画风，猿音、小黑、阿酒、小火驴四个纸偶跟着音乐表演——按拍速、能量、人声、情绪
    /// 和歌词里的意象换动作，每句歌词换一个镜头（夜空、雨夜、花田）。暂停时摘下耳机看镜头，点角色会打招呼。
    case watercolorTheater

    static let storageKey = "primuse.fullscreenPlayerEffect"
    static let defaultValue = FullscreenPlayerEffect.native
    static let immersiveCases = allCases.filter { !$0.isNative }

    var id: String { rawValue }
    var isNative: Bool { self == .native }

    var rawValue: String {
        switch self {
        case .native: "native"
        case .coverGallery: "coverGallery"
        case .flowingLines: "flowingLines"
        case .radialPulse: "radialPulse"
        case .vinylDeck: "vinylDeck"
        case .auroraVeil: "auroraVeil"
        case .spectrumHorizon: "spectrumHorizon"
        case .particleBloom: "particleBloom"
        case .albumFlow: "albumFlow"
        case .chladniPlate: "chladniPlate"
        case .fireflySync: "fireflySync"
        case .flyBrain: "flyBrain"
        case .kineticLyrics: "kineticLyrics"
        case .watercolorStorybook: "watercolorStorybook"
        case .watercolorTheater: "watercolorTheater"
        }
    }

    /// 把旧实现的存储值迁移到最接近的新效果类型，避免升级后选项失效。
    init?(rawValue: String) {
        switch rawValue {
        case "native":
            self = .native
        case "coverGallery", "coverWall",
             "coverFlow", "cover", "deepField", "ambientBloom", "amberDust", "jadeMoss",
             "sectionIndigo", "duotone", "daylight", "ambientRefined", "editorial", "coverDriven":
            self = .coverGallery
        case "flowingLines", "contour",
             "kineticTitle", "typography", "typeWall", "lyricStage", "lyrics":
            self = .flowingLines
        case "lightRhythm", "lightField", "liquidChrome", "starryNight", "starField":
            self = .auroraVeil
        case "radialPulse", "radialSpectrum":
            self = .radialPulse
        case "liveWaveform", "spectrum", "visualizer", "mirrorStage":
            self = .spectrumHorizon
        case "vinylDeck", "vinyl", "compactDisc":
            self = .vinylDeck
        case "auroraVeil", "auroraDrift":
            self = .auroraVeil
        case "spectrumHorizon":
            self = .spectrumHorizon
        case "particleBloom":
            self = .particleBloom
        case "albumFlow":
            self = .albumFlow
        case "chladniPlate":
            self = .chladniPlate
        case "fireflySync":
            self = .fireflySync
        case "flyBrain":
            self = .flyBrain
        case "kineticLyrics":
            self = .kineticLyrics
        case "watercolorStorybook":
            self = .watercolorStorybook
        case "watercolorTheater":
            self = .watercolorTheater
        default:
            return nil
        }
    }

    var collection: FullscreenEffectCollection {
        switch self {
        case .native: .native
        case .coverGallery, .vinylDeck, .albumFlow: .coverReactive
        case .flowingLines, .auroraVeil, .kineticLyrics, .watercolorStorybook, .watercolorTheater: .sceneMotion
        case .radialPulse, .spectrumHorizon, .particleBloom, .chladniPlate, .fireflySync, .flyBrain: .audioReactive
        }
    }

    var scene: ImmersiveEffectScene {
        switch self {
        case .native, .coverGallery: .coverGallery
        case .flowingLines: .flowingLines
        case .radialPulse: .radialPulse
        case .vinylDeck: .vinylDeck
        case .auroraVeil: .auroraVeil
        case .spectrumHorizon: .spectrumHorizon
        case .particleBloom: .particleBloom
        case .albumFlow: .albumFlow
        case .chladniPlate: .chladniPlate
        case .fireflySync: .fireflySync
        case .flyBrain: .flyBrain
        case .kineticLyrics: .kineticLyrics
        case .watercolorStorybook: .watercolorStorybook
        case .watercolorTheater: .watercolorTheater
        }
    }

    /// 所有沉浸画面共用同一套浮动按钮外观，避免同级操作有无底色不一致。
    var chromeFamily: ImmersiveEffectChromeFamily { .showcase }
    var lyricsOverlay: ImmersiveLyricsOverlayKind { .none }
    var displaysLyrics: Bool { !isNative }
    /// 浅色画面：控件换成深色墨、亮玻璃（三端全屏页按它切换）。水彩小剧场以夜空、雨夜两个深色镜头为主，
    /// 控件照深色画面配；花田镜头里歌名和歌词自己换成深色字。
    var prefersLightContent: Bool { self == .watercolorStorybook }
    var usesRealtimeSpectrum: Bool {
        switch self {
        case .radialPulse, .spectrumHorizon, .particleBloom, .chladniPlate, .fireflySync, .flyBrain: true
        default: false
        }
    }
    /// 有频谱就拿来用的效果：除了跟着频谱的那几种，「动态歌词」的背景也跟着鼓点动，读不到频谱时改跟歌词的
    /// 字头；「水彩绘本」的封面跟着鼓点弹，读不到时只轻轻呼吸；「水彩小剧场」的角色按频谱判断怎么演，读不到时
    /// 跟着歌词唱、按固定拍子摇。所以都不提示「读不到频谱」——那个提示只看 `usesRealtimeSpectrum`。
    var readsRealtimeSpectrum: Bool {
        usesRealtimeSpectrum || self == .kineticLyrics || self == .watercolorStorybook || self == .watercolorTheater
    }
    var usesShowcaseChrome: Bool { !isNative }

    /// 效果面板里看到的顺序：按 `FullscreenEffectCollection` 分组排，原生打头。
    /// 手机的效果抽屉和捏合换效果都按它走；macOS 的数字快捷键仍按声明顺序（`immersiveCases`）。
    static let groupedCases: [FullscreenPlayerEffect] = FullscreenEffectCollection.allCases.flatMap(\.effects)

    /// 捏合换效果：按抽屉里的顺序往前 / 往后挪，绕圈，跳过原生 —— 原生要换宿主，只能在抽屉里点选。
    func advanced(by offset: Int) -> FullscreenPlayerEffect {
        let values = Self.groupedCases.filter { !$0.isNative }
        guard !values.isEmpty, offset != 0 else { return self }
        // 原生排在抽屉第一张：从它往后是第一种效果，往前绕到最后一种。
        let index = values.firstIndex(of: self) ?? (offset > 0 ? -1 : 0)
        let wrapped = ((index + offset) % values.count + values.count) % values.count
        return values[wrapped]
    }

    private var localizationStem: String {
        switch self {
        case .native: "native"
        case .coverGallery: "cover_gallery"
        case .flowingLines: "flowing_lines"
        case .radialPulse: "radial_pulse"
        case .vinylDeck: "vinyl_deck"
        case .auroraVeil: "aurora_veil"
        case .spectrumHorizon: "spectrum_horizon"
        case .particleBloom: "particle_bloom"
        case .albumFlow: "cover_flow"
        case .chladniPlate: "chladni_plate"
        case .fireflySync: "firefly_sync"
        case .flyBrain: "fly_brain"
        case .kineticLyrics: "kinetic_lyrics"
        case .watercolorStorybook: "watercolor_storybook"
        case .watercolorTheater: "watercolor_theater"
        }
    }

    private var titleLocalizationKey: String { "fullscreen_effect_\(localizationStem)" }
    /// 封面流改成唱片架以后换了一套说法（原来那两句写的是斜立的封面和倒影）。
    private var descriptionStem: String {
        self == .albumFlow ? "\(titleLocalizationKey)_rack" : titleLocalizationKey
    }
    private var subtitleLocalizationKey: String { "\(descriptionStem)_subtitle" }
    private var motionLocalizationKey: String { "\(descriptionStem)_motion" }

    var localizedTitle: String {
        PMString(titleLocalizationKey)
    }

    var localizedSubtitle: String {
        PMString(subtitleLocalizationKey)
    }

    var motionDescription: String {
        PMString(motionLocalizationKey)
    }

    var symbolName: String {
        switch self {
        case .native: "rectangle.inset.filled"
        case .coverGallery: "square.grid.3x3.fill"
        case .flowingLines: "scribble.variable"
        case .radialPulse: "waveform.circle.fill"
        case .vinylDeck: "opticaldisc.fill"
        case .auroraVeil: "moon.stars.fill"
        case .spectrumHorizon: "chart.bar.xaxis"
        case .particleBloom: "aqi.medium"
        case .albumFlow: "rectangle.stack.fill"
        case .chladniPlate: "squareshape.split.3x3"
        case .fireflySync: "sparkles"
        case .flyBrain: "brain"
        case .kineticLyrics: "textformat.size"
        case .watercolorStorybook: "paintbrush.pointed.fill"
        case .watercolorTheater: "theatermasks.fill"
        }
    }
}

extension FullscreenPlayerEffect {
    /// 自动轮换(#312)在哪几种里挑:原生播放页不算;只换声音响应的时候就是那一类。
    static func rotationPool(_ scope: ImmersiveEffectRotationScope) -> [FullscreenPlayerEffect] {
        switch scope {
        case .all: immersiveCases
        case .audioReactive: immersiveCases.filter { $0.collection == .audioReactive }
        }
    }
}

extension ImmersiveKineticScene {
    /// 画面都是柔和的光与雾、没有细线：手机上按 1 倍画布画就看不出差别（`ImmersiveKineticSceneBackdrop`）。
    var rendersSoftly: Bool {
        switch self {
        case .rainGlass, .ripplePond, .daylight, .godRays, .inkBloom: true
        default: false
        }
    }

    /// 设置里列背景的顺序：安静的一组在前，激烈的一组在后。
    static let menuOrder = allCases.filter { !$0.isEnergetic } + allCases.filter(\.isEnergetic)

    var localizedTitle: String {
        switch self {
        case .rainGlass: String(localized: "kinetic_scene_rain_glass")
        case .ripplePond: String(localized: "kinetic_scene_ripple_pond")
        case .daylight: String(localized: "kinetic_scene_daylight")
        case .warpTunnel: String(localized: "kinetic_scene_warp_tunnel")
        case .thunderstorm: String(localized: "kinetic_scene_thunderstorm")
        case .godRays: String(localized: "kinetic_scene_god_rays")
        case .starTrails: String(localized: "kinetic_scene_star_trails")
        case .caustics: String(localized: "kinetic_scene_caustics")
        case .inkBloom: String(localized: "kinetic_scene_ink_bloom")
        case .laserShow: String(localized: "kinetic_scene_laser_show")
        case .neonDrive: String(localized: "kinetic_scene_neon_drive")
        case .marbleDrop: String(localized: "kinetic_scene_marble_drop")
        case .noteHighway: String(localized: "kinetic_scene_note_highway")
        case .saberSlash: String(localized: "kinetic_scene_saber_slash")
        }
    }
}

extension ImmersiveKineticScenePreference {
    /// 设置里「动态歌词背景」的选项（存的值、显示的名字）：第一项是每首歌随机，后面按 `menuOrder` 排。
    static var options: [(value: String, title: String)] {
        [(automaticValue, String(localized: "kinetic_scene_automatic"))]
            + ImmersiveKineticScene.menuOrder.map { ($0.rawValue, $0.localizedTitle) }
    }

    /// 存的值整理成选项里有的那一个：认不出来（更新的版本存的场景）时按每首歌随机显示。
    static func normalized(_ storedValue: String) -> String {
        fixedScene(storedValue: storedValue)?.rawValue ?? automaticValue
    }
}

extension ImmersiveEffectRotationMode {
    var localizedTitle: String {
        switch self {
        case .off: String(localized: "immersive_effect_rotation_off")
        case .perSong: String(localized: "immersive_effect_rotation_per_song")
        case .minutes1: String(localized: "immersive_effect_rotation_minutes_1")
        case .minutes2: String(localized: "immersive_effect_rotation_minutes_2")
        case .minutes5: String(localized: "immersive_effect_rotation_minutes_5")
        case .minutes10: String(localized: "immersive_effect_rotation_minutes_10")
        }
    }
}

extension ImmersiveEffectRotationScope {
    var localizedTitle: String {
        switch self {
        case .audioReactive: FullscreenEffectCollection.audioReactive.title
        case .all: String(localized: "immersive_effect_rotation_scope_all")
        }
    }
}

/// 全屏页什么时候数着时间准备换下一种:定时档、正在播、页面在前台、没在省电休憩、效果抽屉没开着。
/// 眼前的效果也算在里面,换上一种就从头再数。
struct ImmersiveEffectRotationSchedule: Hashable {
    let mode: ImmersiveEffectRotationMode
    let displayedEffect: String
    let isRunning: Bool

    var interval: TimeInterval? { isRunning ? mode.interval : nil }
}

/// 全屏效果眼前换上的那一种,和换场时那一下柔焦;iPhone / iPad、Mac、Apple TV 的全屏页共用,自动轮换(#312)的
/// 计时由各页按 `ImmersiveEffectRotationSchedule` 自己做。轮换换上来的只在这一次全屏里有效:不写回所选效果(那是
/// 三端同步的设置),手动换了效果、或者别的设备改了所选效果,就回到所选的那一种。
///
/// 换场(轮换和手动换都一样):旧画面略微放大、虚化、压暗着退下,换成新的一种以后再从虚化里落定。舞台里有实时模糊和
/// Canvas,两套场景叠着交叉淡化太重,所以同一时刻只画一种。换歌时整幅从轻微虚化里落定一下(封面流、动态歌词
/// 自己有换歌的动画,不做)。
@MainActor
@Observable
final class ImmersiveEffectRotator {
    /// 轮换换上来的效果;nil 时显示用户选定的那一种。
    private(set) var rotatedEffect: FullscreenPlayerEffect?
    /// 手动换场时,虚化到底之前先留着的旧效果。
    private(set) var heldEffect: FullscreenPlayerEffect?
    /// 柔焦的深浅:0 清楚,1 虚化、压暗到底。
    private(set) var softFocus: Double = 0
    /// 柔焦时整幅的缩放:退下时放大一点,新的一种从略大落回原样。不缩到 1 以下,画面边上不会露出底色。
    private(set) var focusScale: Double = 1
    @ObservationIgnored private var queue = ImmersiveEffectRotationQueue()
    @ObservationIgnored private var transitionTask: Task<Void, Never>?

    private static let outDuration: TimeInterval = 0.42
    private static let inDuration: TimeInterval = 0.58
    private static let outScale = 1.06
    private static let inScale = 1.035
    /// 换歌时从多深的虚化里落定、用多久。
    private static let songSettleFocus = 0.5
    private static let songSettleDuration: TimeInterval = 0.65

    /// 舞台上正画着的那一种:手动换场虚化到底之前还是旧的。
    func displayedEffect(selected: FullscreenPlayerEffect) -> FullscreenPlayerEffect {
        heldEffect ?? rotatedEffect ?? selected
    }

    /// 选择器里该高亮的那一种:轮换换上来的,或者刚选的(哪怕舞台还在换场)。
    func highlightedEffect(selected: FullscreenPlayerEffect) -> FullscreenPlayerEffect {
        rotatedEffect ?? selected
    }

    /// 回到所选的那一种。手动换场做到一半时只丢掉轮换结果,换场照常做完;否则换场停下、画面变清楚。
    func reset() {
        rotatedEffect = nil
        guard heldEffect == nil else { return }
        transitionTask?.cancel()
        transitionTask = nil
        settleImmediately(animated: true)
    }

    /// 手动换效果(抽屉、捏合、选择器、快捷键)时调用,紧接着再写入所选效果:旧画面先柔焦着退下,换成新选的再
    /// 从虚化里落定。换场途中又选了一次,就接着退下、最后换到最新选的那一种。减弱动态效果时直接换。
    func beginManualChange(from current: FullscreenPlayerEffect, reduceMotion: Bool) {
        rotatedEffect = nil
        guard !reduceMotion else {
            transitionTask?.cancel()
            transitionTask = nil
            heldEffect = nil
            settleImmediately(animated: false)
            return
        }
        if heldEffect == nil { heldEffect = current }
        runTransition { [weak self] in
            self?.heldEffect = nil
        }
    }

    /// 换到候选里的下一种。减弱动态效果时直接换,不做柔焦。
    func advance(selected: FullscreenPlayerEffect, scope: ImmersiveEffectRotationScope, reduceMotion: Bool) {
        let current = displayedEffect(selected: selected)
        let pool = FullscreenPlayerEffect.rotationPool(scope).map(\.rawValue)
        guard let raw = queue.next(after: current.rawValue, pool: pool),
              let next = FullscreenPlayerEffect(rawValue: raw) else { return }
        let target: FullscreenPlayerEffect? = next == selected ? nil : next
        guard !reduceMotion else {
            transitionTask?.cancel()
            transitionTask = nil
            heldEffect = nil
            settleImmediately(animated: false)
            rotatedEffect = target
            return
        }
        runTransition { [weak self] in
            self?.heldEffect = nil
            self?.rotatedEffect = target
        }
    }

    /// 换歌了:整幅从轻微虚化里落定一下。正在换场、减弱动态效果、省电休憩时不做;封面流、动态歌词自己有换歌的动画。
    func settleAfterSongChange(on effect: FullscreenPlayerEffect, isEnabled: Bool) {
        guard isEnabled, transitionTask == nil, effect != .albumFlow, effect != .kineticLyrics else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            softFocus = Self.songSettleFocus
            focusScale = 1 + (Self.inScale - 1) * Self.songSettleFocus
        }
        withAnimation(.easeOut(duration: Self.songSettleDuration)) {
            softFocus = 0
            focusScale = 1
        }
    }

    /// 退下 → 换上 → 落定。`swap` 在虚化到底、画面最暗的那一刻无动画地换场景。
    private func runTransition(swap: @escaping @MainActor @Sendable () -> Void) {
        transitionTask?.cancel()
        transitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            withAnimation(.easeIn(duration: Self.outDuration)) {
                self.softFocus = 1
                self.focusScale = Self.outScale
            }
            try? await Task.sleep(for: .seconds(Self.outDuration))
            guard !Task.isCancelled else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                swap()
                self.focusScale = Self.inScale
            }
            // 留一帧给新场景建好再落定,不让上一种的最后一帧闪回来。
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: Self.inDuration)) {
                self.softFocus = 0
                self.focusScale = 1
            }
            self.transitionTask = nil
        }
    }

    private func settleImmediately(animated: Bool) {
        guard softFocus > 0 || focusScale != 1 else { return }
        if animated {
            withAnimation(.easeOut(duration: Self.inDuration)) {
                softFocus = 0
                focusScale = 1
            }
        } else {
            softFocus = 0
            focusScale = 1
        }
    }
}

/// 换场柔焦落在舞台上的样子:缩放、虚化、压暗。三端全屏页都挂在舞台外面,控件不受影响。
/// 清楚的时候三样都是原样,舞台不会多走一遍模糊。
struct ImmersiveSoftFocusEffect: ViewModifier {
    let softFocus: Double
    let scale: Double
    /// 虚化到底时的模糊半径(点)。
    let maximumBlur: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale)
            .blur(radius: maximumBlur * CGFloat(softFocus))
            .overlay {
                Color.black
                    .opacity(0.55 * softFocus)
                    .allowsHitTesting(false)
            }
    }
}

enum ImmersiveLyricsMotionSettings {
    static let storageKey = "primuse.immersiveLyricsMotionEnabled"
    static let defaultValue = true
}

extension ImmersiveFrameRateMode {
    var localizedTitle: String {
        String(localized: String.LocalizationValue(titleKey))
    }

    /// 换到 60 帧或跟随屏幕之前那段说明：各端耗的东西不一样，电视没有电池。
    static var highRefreshExplanation: String {
        #if os(tvOS)
        String(localized: "immersive_high_refresh_message_tv")
        #elseif os(macOS)
        String(localized: "immersive_high_refresh_message_mac")
        #else
        String(localized: "immersive_high_refresh_message_ios")
        #endif
    }
}

extension ImmersiveMotionIntensity {
    var localizedTitle: String {
        String(localized: String.LocalizationValue(titleKey))
    }
}

/// 低电量模式与发热状态，全屏页和设置页共用一份。两个通知都可能在后台线程上发出：
/// 观察者挂 `queue: nil` 再回主线程改，不让发通知的线程去等主线程。
@MainActor
@Observable
final class ImmersiveDeviceConditions {
    static let shared = ImmersiveDeviceConditions()

    private(set) var constraint: ImmersiveDeviceConstraint?
    /// 有点热（发热状态过了「正常」）或开着低电量模式：均衡档下按六十帧起步的层压到三十帧
    /// （`ImmersiveFrameRateMode.minimumInterval(fastBase:televisionFloor:)`），不提示。
    private(set) var capsFastLayers = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        refresh()
        let center = NotificationCenter.default
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in
                Task { @MainActor in ImmersiveDeviceConditions.shared.refresh() }
            })
        }
    }

    func refresh() {
        let info = ProcessInfo.processInfo
        let thermalIsSerious = info.thermalState == .serious || info.thermalState == .critical
        #if os(tvOS)
        // Apple TV 没有低电量模式。
        let lowPowerModeEnabled = false
        #else
        let lowPowerModeEnabled = info.isLowPowerModeEnabled
        #endif
        let next = ImmersiveDeviceConstraint.current(
            lowPowerModeEnabled: lowPowerModeEnabled,
            thermalStateIsSerious: thermalIsSerious
        )
        if next != constraint { constraint = next }
        let warm = info.thermalState != .nominal || lowPowerModeEnabled
        if warm != capsFastLayers { capsFastLayers = warm }
    }

    /// 选的档位经当前设备状态封顶之后，全屏页实际用的那一组。
    func budget(
        frameRate: ImmersiveFrameRateMode,
        intensity: ImmersiveMotionIntensity
    ) -> ImmersiveRenderBudget {
        ImmersiveRenderBudget(selectedFrameRate: frameRate, selectedIntensity: intensity, constraint: constraint)
    }
}

extension ImmersiveRenderBudget {
    /// 临时降档的说明：第一行写原因，第二行写降到了哪一档；没降档时为 nil。
    var noticeItem: ImmersiveStageNoticeItem? {
        guard let constraint else { return nil }
        let title: String
        let symbol: String
        switch constraint {
        case .lowPowerMode:
            title = String(localized: "immersive_power_reason_low_power")
            symbol = "battery.25percent"
        case .thermal:
            title = String(localized: "immersive_power_reason_thermal")
            symbol = "thermometer.high"
        }
        let detail: String
        switch (lowersFrameRate, lowersIntensity) {
        case (true, true): detail = String(localized: "immersive_power_lowered_both")
        case (true, false): detail = String(localized: "immersive_power_lowered_frame_rate")
        default: detail = String(localized: "immersive_power_lowered_intensity")
        }
        return ImmersiveStageNoticeItem(
            id: "power.\(constraint.rawValue).\(lowersFrameRate).\(lowersIntensity)",
            symbol: symbol,
            title: title,
            detail: detail
        )
    }
}

extension ImmersiveStageNoticeItem {
    /// 这首歌拿不到声音数据，跟着声音动的效果停在原地。
    static var spectrumUnavailable: ImmersiveStageNoticeItem {
        ImmersiveStageNoticeItem(
            id: "spectrum.unavailable",
            symbol: "waveform.slash",
            title: String(localized: "immersive_spectrum_unavailable_title"),
            detail: String(localized: "immersive_spectrum_unavailable_detail")
        )
    }
}

/// 「跟随屏幕」档按屏幕最高刷新率发布频谱，免得在 60 Hz 屏上空算一倍。
@MainActor
enum ImmersiveDisplayRefresh {
    static var maximumFramesPerSecond: Int {
        #if os(macOS)
        return NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60
        #else
        let maximum = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen.maximumFramesPerSecond }
            .max() ?? 60
        #if os(iOS)
        // iPhone 没在 Info.plist 声明 CADisableMinimumFrameDurationOnPhone 时，
        // 应用里的动画最高只到 60 帧，ProMotion 屏报 120 也画不到。
        if UIDevice.current.userInterfaceIdiom == .phone,
           Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone") as? Bool != true {
            return min(maximum, 60)
        }
        #endif
        return maximum
        #endif
    }
}

/// 只同步所选全屏呈现方式，不同步各端的动画强度、控件显隐或版式状态。
/// (音乐播放页上几个位置放哪些按钮是另一件事，由 `InterfaceLayoutSync` 同步。)
/// 走 `CloudKVSSync` 那套带修订号的键: 同步开关、初次下载、换账号都由它统一
/// 处理。以前这里自带一份同步逻辑, 绕过了总开关, 新装设备还会把默认值推上云端。
@MainActor
final class FullscreenPlayerEffectSync {
    static let shared = FullscreenPlayerEffectSync()
    static let didChangeNotification = Notification.Name("primuse.fullscreenEffect.didChange")

    private let defaults = UserDefaults.standard
    private var isInstalled = false

    private init() {}

    func install() {
        guard !isInstalled else { return }
        isInstalled = true
        normalizeLocalValue()
        CloudKVSSync.shared.register(key: FullscreenPlayerEffect.storageKey) { [weak self] in
            guard let self else { return }
            self.normalizeLocalValue()
            let raw = self.defaults.string(forKey: FullscreenPlayerEffect.storageKey)
                ?? FullscreenPlayerEffect.defaultValue.rawValue
            NotificationCenter.default.post(name: Self.didChangeNotification, object: raw)
        }
    }

    func select(_ effect: FullscreenPlayerEffect) {
        install()
        defaults.set(effect.rawValue, forKey: FullscreenPlayerEffect.storageKey)
        CloudKVSSync.shared.markChanged(key: FullscreenPlayerEffect.storageKey)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: effect.rawValue)
    }

    private func normalizeLocalValue() {
        let stored = defaults.string(forKey: FullscreenPlayerEffect.storageKey) ?? ""
        guard let effect = FullscreenPlayerEffect(rawValue: stored) else {
            defaults.set(FullscreenPlayerEffect.defaultValue.rawValue, forKey: FullscreenPlayerEffect.storageKey)
            return
        }
        if stored != effect.rawValue {
            defaults.set(effect.rawValue, forKey: FullscreenPlayerEffect.storageKey)
        }
    }
}

extension FullscreenPlayerEffect {
    /// 外接屏选「全屏效果」时用哪一种:单独选过就用选的;没选过跟着播放页的全屏效果,
    /// 那边是「原生」时(外接屏上没有原生全屏那一页)用流动封面墙。
    static func externalDisplayEffect(
        storedValue: String,
        playerEffectValue: String
    ) -> FullscreenPlayerEffect {
        if let chosen = FullscreenPlayerEffect(rawValue: storedValue), !chosen.isNative {
            return chosen
        }
        if let following = FullscreenPlayerEffect(rawValue: playerEffectValue), !following.isNative {
            return following
        }
        return .coverGallery
    }
}


enum ImmersiveDiscStyle: String, CaseIterable, Identifiable {
    case vinyl
    case compactDisc

    static let storageKey = "immersiveDiscStyle"
    var id: String { rawValue }
    var hasTonearm: Bool { self == .vinyl }
    var titleKey: String { self == .vinyl ? "immersive_disc_vinyl" : "fullscreen_effect_compact_disc" }
    var symbol: String { self == .vinyl ? "opticaldisc.fill" : "opticaldisc" }
}
