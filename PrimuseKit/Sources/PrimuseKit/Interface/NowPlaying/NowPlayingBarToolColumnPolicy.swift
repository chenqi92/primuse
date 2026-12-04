import Foundation

/// iPhone Duo 这类把系统栏竖排到屏幕一侧(系统竖栏)的设备上,播放页的次要操作(收起、搜索、设置、歌词、
/// 接下来播放、喜欢、投放、全屏效果、更多)排不排进竖栏那一列,播放器本体让不让开竖栏。
///
/// 「播放页样式与按钮」里的「按钮放在侧边竖栏」(默认开)关掉时不排那一列:按钮回到播放页本体,排法和普通
/// iPhone 一样;本体照旧让开竖栏那一侧的安全区,和开着时是同一副版面,封面照旧铺到屏幕边。
public enum NowPlayingBarToolColumnPolicy {
    /// 键名不带点号(见 #344:带点号的 `@AppStorage` 键会引起设置项通知风暴)。
    public static let storageKey = "playerBarToolColumn"
    public static let enabledByDefault = true
    /// 随 iCloud、设置备份与扫码直传一起走。
    public static let preferenceKeys = [storageKey]

    /// 系统竖栏(和那一列)在哪一侧,按前后沿算。
    public enum Side: Sendable, Equatable {
        case leading
        case trailing
    }

    /// 内屏的排法:摊平(横握分栏,或竖握只有播放器一栏)、桌面半折。外屏、普通 iPhone 没有排法(nil)。
    public enum Arrangement: Sendable, Equatable {
        case split
        case tabletop
    }

    public struct Context: Sendable, Equatable {
        /// 系统竖栏在哪一侧;没有竖栏(普通 iPhone、iPad、Mac、Xcode 27.0 构建)为 nil。
        public var verticalBar: Side?
        public var isLiveRadio: Bool
        /// 全屏效果(另一页,有自己的控件)开着。
        public var isFullscreenPlayerPresented: Bool
        /// 全屏歌词(自己的控件,四秒淡出)开着。
        public var showsImmersiveLyrics: Bool
        public var arrangement: Arrangement?
        /// 手机横屏那副骨架(外屏横握,内屏收起右栏后放大的那一副)。
        public var usesLandscapeSkeleton: Bool
        public var landscapeMode: NowPlayingLandscapeMode
        public var layoutMode: NowPlayingPlayerLayoutMode
        /// MV 的画面已经放出来了(横屏时整屏是视频,有自己的控件)。
        public var showsMusicVideoPicture: Bool

        public init(
            verticalBar: Side?,
            isLiveRadio: Bool = false,
            isFullscreenPlayerPresented: Bool = false,
            showsImmersiveLyrics: Bool = false,
            arrangement: Arrangement? = nil,
            usesLandscapeSkeleton: Bool = false,
            landscapeMode: NowPlayingLandscapeMode = .none,
            layoutMode: NowPlayingPlayerLayoutMode = .portrait,
            showsMusicVideoPicture: Bool = false
        ) {
            self.verticalBar = verticalBar
            self.isLiveRadio = isLiveRadio
            self.isFullscreenPlayerPresented = isFullscreenPlayerPresented
            self.showsImmersiveLyrics = showsImmersiveLyrics
            self.arrangement = arrangement
            self.usesLandscapeSkeleton = usesLandscapeSkeleton
            self.landscapeMode = landscapeMode
            self.layoutMode = layoutMode
            self.showsMusicVideoPicture = showsMusicVideoPicture
        }
    }

    public struct Placement: Sendable, Equatable {
        /// 那一列排在哪一侧;nil 是不排,按钮在播放页本体里。
        public var column: Side?
        /// 播放器本体让开哪一侧的竖栏(按安全区排在另一侧);nil 是整屏居中、只让开遮挡区。
        public var keepsClearOf: Side?

        public init(column: Side?, keepsClearOf: Side?) {
            self.column = column
            self.keepsClearOf = keepsClearOf
        }

        /// 这副构图本来能排那一列:「更多」菜单里那个快捷开关只在这时出现,开关切换才看得出变化。
        public var offersToggle: Bool { keepsClearOf != nil }

        /// 不排那一列,也不让位(没有竖栏,或这副构图有自己的控件)。
        public static let unplaced = Placement(column: nil, keepsClearOf: nil)
    }

    /// 这副构图能不能把按钮排进竖栏那一列,能的话在哪一侧(不看开关)。全屏歌词、全屏效果、MV 横屏、电台、
    /// 桌面半折各有自己的控件,不排;竖屏以外的普通版面(手机横屏骨架之外的歌词横屏、宽横屏)也不排。
    public static func eligibleSide(in context: Context) -> Side? {
        guard let side = context.verticalBar,
              !context.isLiveRadio,
              !context.isFullscreenPlayerPresented,
              !context.showsImmersiveLyrics
        else { return nil }
        switch context.arrangement {
        case .split?: return side
        case .tabletop?: return nil
        case nil: break
        }
        if context.usesLandscapeSkeleton { return side }
        switch context.landscapeMode {
        case .none:
            return context.layoutMode == .portrait ? side : nil
        case .musicVideo:
            return context.showsMusicVideoPicture ? nil : side
        case .immersiveLyrics, .standardLyrics:
            return nil
        }
    }

    /// 开关打开时排在能排的那一侧;关掉时不排,播放器本体照旧让开那一侧。
    public static func placement(in context: Context, isEnabled: Bool) -> Placement {
        let side = eligibleSide(in: context)
        return Placement(column: isEnabled ? side : nil, keepsClearOf: side)
    }
}
