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

    // MARK: - 那一列排在哪儿

    /// 那一列里两组玻璃胶囊之间的距离、胶囊的内边距。
    public static let groupSpacing = 12.0
    public static let capsulePadding = 4.0
    /// 整列一起缩时每颗最小多大(`OcclusionAvoidancePolicy.columnFit` 的下限)。
    public static let minimumItemSize = 34.0

    public struct ColumnFrame: Equatable, Sendable {
        /// 那一列的中线(横向,屏幕坐标)。
        public var centerX: Double
        /// 那一列能占的一段高度。
        public var segment: OcclusionAvoidancePolicy.ColumnSegment

        public init(centerX: Double, segment: OcclusionAvoidancePolicy.ColumnSegment) {
            self.centerX = centerX
            self.segment = segment
        }
    }

    /// 那一列排在哪儿:横向对准竖栏里的前置摄像头(那一条里最小的一块遮挡区)的中线,系统竖栏的按钮也对着它;
    /// 没有遮挡区时在竖栏正中。纵向按遮挡区实际在哪排(`OcclusionAvoidancePolicy.columnSegment`):在竖栏顶上时
    /// 从它下面往下排,在底下时到它上面为止。`isRight` 是那一列在屏幕右边(已按书写方向换算),`barWidth` 是
    /// 那一侧的安全区宽度。
    public static func columnFrame(
        isRight: Bool,
        barWidth: Double,
        width: Double,
        height: Double,
        occlusions: [OcclusionAvoidancePolicy.Region],
        topInset: Double,
        bottomInset: Double
    ) -> ColumnFrame {
        let side = max(barWidth, 60)
        let band = isRight ? (width - side)...width : 0...side
        let barRegions = occlusions.filter { $0.maxX > band.lowerBound && $0.minX < band.upperBound }
        let camera = barRegions.min { $0.width * $0.height < $1.width * $1.height }
        let centerX = camera.map { $0.minX + $0.width / 2 } ?? (isRight ? width - side / 2 : side / 2)
        let segment = OcclusionAvoidancePolicy.columnSegment(
            regions: barRegions,
            bandMinX: band.lowerBound,
            bandMaxX: band.upperBound,
            height: height,
            topInset: topInset,
            bottomInset: bottomInset,
            margin: 12
        )
        return ColumnFrame(centerX: centerX, segment: segment)
    }

    /// 音乐时中间那一组(「播放页按钮」底栏那一串)最多摆几颗:整列按最小的键也排不下时只摆前几颗,其余进「更多」。
    /// 上面一组是收起(与搜索、设置,共 `navigationCount` 颗),下面一组至少留投放(摆着时)与更多。
    public static func musicMiddleLimit(segmentLength: Double, navigationCount: Int, showsAirPlay: Bool) -> Int {
        let fits = ((segmentLength - groupSpacing * 2 - capsulePadding * 6) / minimumItemSize).rounded(.down)
        guard fits.isFinite else { return 0 }
        return max(0, fits.finiteInt() - navigationCount - (showsAirPlay ? 2 : 1))
    }

    // MARK: - 那一列的图标多大

    /// 图标的字号占一颗键边长的多少。一列里全用这一个字号、同一个粗细。
    public static let glyphScale = 0.4
    /// 播放 / 暂停键的字号。同一个字号下实心三角和两竖比带框的图标(气泡、图片)矮一截,放大两成才和它们一样高。
    public static let playGlyphScale = 0.48
    /// 播放 / 暂停键的点按范围每边比这一格多出多少(占边长)。它点得最勤,又排在一组的最前面,
    /// 多出来的一圈盖住胶囊的留白,不占旁边的键。
    public static let playTouchOverhang = 0.1
}
