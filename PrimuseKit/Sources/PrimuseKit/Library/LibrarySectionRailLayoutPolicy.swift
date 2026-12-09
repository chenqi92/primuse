import Foundation

/// iPhone Duo 竖栏中间那条资料库分类(App 里的 `LibrarySectionRail`)怎么排:一格多高、一次露几格、要不要上下滑。
///
/// 竖栏中间的空当随页面变:资料库首页上面只有竖排状态栏,放得下全部分类;分类页多了返回和「⋯」,
/// 外屏竖握只剩一百二十来点。放得下时格子按系统标签栏的格距排,放不下先压到最小格距,
/// 再放不下就只露整数格、上下滑 —— 露出来的格子总是完整的,滑动也按格停。
public enum LibrarySectionRailLayoutPolicy {
    public struct Layout: Equatable, Sendable {
        /// 每格的高度。
        public var pitch: Double
        /// 胶囊里一次露出几格。
        public var visibleCount: Int
        /// 分类总数。
        public var itemCount: Int

        /// 分类比露出来的格子多,要上下滑。
        public var scrolls: Bool { visibleCount < itemCount }
        /// 胶囊总高:露出的格子加上下内边距。
        public var height: Double { Double(visibleCount) * pitch + 2 * LibrarySectionRailLayoutPolicy.inset }
        /// 最远能滑到哪(第一格露在最上面时为 0)。
        public var maximumOffset: Double { Double(max(0, itemCount - visibleCount)) * pitch }
    }

    /// 胶囊上下的内边距,选中底色不贴着胶囊的圆头。
    public static let inset = 4.0
    /// 格子再矮,图标和选中底色就挤在一起了。
    public static let minimumPitch = 30.0
    /// 放得下时的格距,和系统竖栏里标签栏那几格差不多。
    public static let preferredPitch = 38.0
    /// 空当再挤(外屏竖握展开灵动岛或录屏、内屏横握),只要放得下一格就继续留在竖栏里上下滑。
    public static let minimumVisibleCount = 1

    /// `available` 是竖栏空当扣掉上下与系统胶囊之间的间距后剩下的高度。放不下时为 nil。
    public static func layout(available: Double, itemCount: Int) -> Layout? {
        guard itemCount > 0, available.isFinite else { return nil }
        let usable = available - 2 * inset
        let evenPitch = (usable / Double(itemCount)).rounded(.down)
        if evenPitch >= minimumPitch {
            return Layout(pitch: min(preferredPitch, evenPitch), visibleCount: itemCount, itemCount: itemCount)
        }
        let visible = Int((usable / minimumPitch).rounded(.down))
        guard visible >= min(itemCount, minimumVisibleCount) else { return nil }
        let pitch = min(preferredPitch, (usable / Double(visible)).rounded(.down))
        return Layout(pitch: pitch, visibleCount: visible, itemCount: itemCount)
    }

    /// 要滑时把选中的那格停在露出那几格的中间(偶数格时偏上),靠头靠尾时贴边。
    /// 返回露在最上面的是第几格。
    public static func firstVisibleIndex(selectedIndex: Int?, layout: Layout) -> Int {
        guard layout.scrolls, let selectedIndex else { return 0 }
        let centered = selectedIndex - (layout.visibleCount - 1) / 2
        return min(max(0, centered), layout.itemCount - layout.visibleCount)
    }

    /// 让选中的那格露在中间时的滑动位置。
    public static func offset(selectedIndex: Int?, layout: Layout) -> Double {
        Double(firstVisibleIndex(selectedIndex: selectedIndex, layout: layout)) * layout.pitch
    }

    /// 手指松开后按格停:停在离落点最近的整格上,不越过两头。
    public static func snappedOffset(_ proposed: Double, layout: Layout) -> Double {
        guard layout.pitch > 0, proposed.isFinite else { return 0 }
        let snapped = (proposed / layout.pitch).rounded() * layout.pitch
        return min(layout.maximumOffset, max(0, snapped))
    }
}

/// 竖栏中间那段空当怎么量出来(App 里的 `LibrarySectionRailProbeView`):沿竖栏中线从上到下逐点问
/// 「点在这里会落到谁身上」,把落在本页内容上的连续一段里最长的那段当空当。
///
/// 弹出的菜单、面板、提示框盖在页面上时,竖栏中线上的点会落到它们身上。这不是竖栏里多了系统按钮,
/// 这次读数整个不算,沿用上次量定的;否则点开竖栏里的「⋯」,分类就从竖栏里退出来,顶上冒出一排页签,
/// 菜单收起后又缩回去。
public enum LibrarySectionRailProbePolicy {
    /// 竖栏中线上的一点落到了哪里。
    public enum Hit: Equatable, Sendable {
        /// 谁也接不住,或者落在这一页自己的内容上(含竖栏里的分类本身)。
        case pageContent
        /// 落在这一页这一层里的系统栏上(返回、「⋯」、标签栏、搜索),或者这一层底下。
        case chrome
        /// 落进竖排状态栏、前置摄像头的遮挡区。
        case occluded
        /// 落在盖在这一页上面的一层上:弹出的菜单、面板、提示框。
        case overlay
    }

    public struct Sample: Equatable, Sendable {
        public var y: Double
        public var hit: Hit

        public init(y: Double, hit: Hit) {
            self.y = y
            self.hit = hit
        }
    }

    public struct Span: Equatable, Sendable {
        public var minY: Double
        public var maxY: Double
        public var height: Double { maxY - minY }

        public init(minY: Double, maxY: Double) {
            self.minY = minY
            self.maxY = maxY
        }
    }

    public enum Reading: Equatable, Sendable {
        /// 最长的那段空当。
        case span(Span)
        /// 竖栏里没有空当(整条都被系统按钮和遮挡区占着)。
        case unavailable
        /// 页面上正盖着别的东西,这次不算。
        case covered
    }

    /// `samples` 按 y 从小到大、等距排列。一段空当从它第一个空着的点到最后一个空着的点;
    /// 一样长时取靠上的那段,只有一个点的不算。
    public static func reading(_ samples: [Sample]) -> Reading {
        var best: Span?
        var runStart: Double?
        var runEnd: Double?
        func closeRun() {
            if let start = runStart, let end = runEnd, end - start > (best?.height ?? 0) {
                best = Span(minY: start, maxY: end)
            }
            runStart = nil
            runEnd = nil
        }
        for sample in samples {
            switch sample.hit {
            case .overlay:
                return .covered
            case .pageContent:
                if runStart == nil { runStart = sample.y }
                runEnd = sample.y
            case .chrome, .occluded:
                closeRun()
            }
        }
        closeRun()
        return best.map(Reading.span) ?? .unavailable
    }
}
