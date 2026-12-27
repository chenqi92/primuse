import Foundation

/// 播放页大封面的样式(「播放页样式与按钮」里选):卡片、铺满或全屏。音乐、播客、电台各存各的键。
///
/// 存的是原始值字符串,经 iCloud 键值同步、设置备份与扫码直传到别的设备。老版本只认 `card` 与 `fullBleed`,
/// 读到不认识的值按卡片画(`NowPlayingArtworkStyle(rawValue:) ?? .card`),只有用户在那台设备上重新选才会写回;
/// 所以这两个原始值不能改,新加的档只能用新的原始值。
public enum NowPlayingArtworkStyle: String, CaseIterable, Sendable {
    /// 一直以来的圆角方图,带阴影,暂停时缩小一点。
    case card
    /// 非铺满拟物唱盘：圆角唱机底座、多变彩胶/动态胶片与唱臂，带起播落针与切歌换盘动效。
    case turntable
    /// 从屏幕顶端铺满整宽,直角,下沿渐隐进播放页背景。
    case fullBleed
    /// 封面等比铺满整个屏幕(从状态栏到屏底),歌名、进度条和按钮叠在封面上,下半部垫一道渐变遮罩。
    /// 只在 iPhone 竖屏的音乐播放页生效(`NowPlayingFullScreenArtworkPolicy`),别处按铺满画。
    case fullScreen

    /// 播放页的哪一页。
    public enum Page: Sendable {
        case music
        case podcast
        case radio
    }

    /// 没存过或认不出的值按卡片,和老版本读到认不出的值时一样。
    public init(storedValue: String) {
        self = NowPlayingArtworkStyle(rawValue: storedValue) ?? .card
    }

    /// 某一页存的值在这一页按哪一档画、设置里显示成哪一档:这一页不给的档按铺满属性退回铺满或卡片。
    public init(storedValue: String, on page: Page) {
        let style = NowPlayingArtworkStyle(storedValue: storedValue)
        self = Self.offered(on: page).contains(style) ? style : (style.bleeds ? .fullBleed : .card)
    }

    /// 这一页可选的几档。播客单集封面、电台台标大多是带字的节目标志,竖着铺满整屏要裁掉一半多的宽度,
    /// 字会被切断;这类图也常常不大,放到整屏发糊。所以这两页只有卡片与铺满。
    public static func offered(on page: Page) -> [NowPlayingArtworkStyle] {
        switch page {
        case .music: allCases
        case .podcast, .radio: [.card, .fullBleed]
        }
    }

    /// 封面贴着屏幕边画(铺满或全屏)。全屏不生效的地方(横屏、iPad、分栏……)按铺满画,
    /// 「封面播放」小组件也按铺满。
    public var bleeds: Bool {
        switch self {
        case .card, .turntable: false
        case .fullBleed, .fullScreen: true
        }
    }

    /// 设置里这一档的名字(本地化键)。
    public var titleKey: String {
        switch self {
        case .card: "player_artwork_style_card"
        case .turntable: "player_artwork_style_turntable"
        case .fullBleed: "player_artwork_style_full_bleed"
        case .fullScreen: "player_artwork_style_full_screen"
        }
    }
}

/// 「全屏」封面什么时候真的铺满整屏:只在 iPhone 竖屏的普通竖版音乐播放页。横屏、iPad、Duo 分栏那一栏、
/// 竖栏里排着按钮那一列、MV、有声书、播客、电台都按铺满画(`NowPlayingArtworkStyle.bleeds`)。
public enum NowPlayingFullScreenArtworkPolicy {
    public struct Context: Equatable, Sendable {
        /// iPhone(含 iPhone Duo)的播放页画布。
        public var isPhone: Bool
        /// 画布高大于宽。
        public var isPortrait: Bool
        /// 普通竖版:不是分栏里的那一栏、竖栏里没排着按钮那一列、封面不用伸出版面那一列画到屏幕边。
        public var isStandardColumn: Bool
        /// 正在放的是音乐:不是 MV、有声书、播客、电台。
        public var isMusic: Bool

        public init(isPhone: Bool, isPortrait: Bool, isStandardColumn: Bool, isMusic: Bool) {
            self.isPhone = isPhone
            self.isPortrait = isPortrait
            self.isStandardColumn = isStandardColumn
            self.isMusic = isMusic
        }
    }

    public static func fillsScreen(style: NowPlayingArtworkStyle, context: Context) -> Bool {
        style == .fullScreen && context.isPhone && context.isPortrait && context.isStandardColumn && context.isMusic
    }
}
