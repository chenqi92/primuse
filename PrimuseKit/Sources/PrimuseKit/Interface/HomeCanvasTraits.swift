import Foundation

/// 首页铺在什么样的画布上：多宽多高、是不是 iPhone、尺寸等级是哪一档。
///
/// 首页本体和「设置 › 外观 › 首页」里的两种编辑预览（默认首页、自由排版）都按这一份取尺寸档位、排法与网格列数，
/// 预览才和真首页一个样。
public struct HomeCanvasTraits: Equatable, Sendable {
    public var isPhone: Bool
    public var isRegularWidth: Bool
    public var isCompactHeight: Bool
    /// 还没量到时是 0。
    public var width: Double
    public var height: Double

    public init(isPhone: Bool, isRegularWidth: Bool, isCompactHeight: Bool, width: Double, height: Double) {
        self.isPhone = isPhone
        self.isRegularWidth = isRegularWidth
        self.isCompactHeight = isCompactHeight
        self.width = width
        self.height = height
    }

    /// iPhone 上按 iPad 那档取值的最窄画布：iPhone Duo 内屏竖握（约 626–669）够，外屏（466 以内）不够。
    public static let phonePadMetricsMinimumWidth: Double = 600

    /// iPhone Duo 内屏横握：区块占整行或半栏，横排封面随画布放大 —— 像「音乐」那样，外屏的竖向单栏在内屏变宽时
    /// 重排，内容与顺序不变。
    public var isUnfoldedPhone: Bool {
        WideCanvasColumnsPolicy.usesTwoColumns(
            isPhone: isPhone,
            isRegularWidth: isRegularWidth,
            isCompactHeight: isCompactHeight,
            width: width,
            height: height
        )
    }

    /// 宽画布（iPad 横屏、Duo 内屏横握）：横排占整行，列表、网格两两并排（可在「自定义」里改）。
    public var isWide: Bool {
        HomeWideArrangementPolicy.usesWideArrangement(
            isRegularWidth: isRegularWidth,
            isCompactHeight: isCompactHeight,
            width: width,
            height: height
        )
    }

    /// 是不是该按 iPad 那档取尺寸与条目数。
    ///
    /// 大屏手机横屏也是常规宽度，只看宽度会把 iPad 的大卡片、成倍的条目数搬进一个只有四百来点高的视口 ——
    /// 同一个 App 在两台手机上长成两副样子。常规宽度还得配上常规高度才算 iPad。
    ///
    /// iPhone（iPhone Duo 内屏竖握）还要画布真有内屏那么宽：展开的那一刻尺寸等级已经变成常规，量出来的尺寸可能
    /// 还是外屏的，这一帧照外屏的样子排，不先闪一下 iPad 的大卡片单栏。还没量到尺寸（刚出现）时照旧按尺寸等级。
    public var usesPadMetrics: Bool {
        isRegularWidth && !isCompactHeight && !isUnfoldedPhone
            && (!isPhone || width <= 0 || width >= Self.phonePadMetricsMinimumWidth)
    }

    /// 只放大横向封面，网格列数、区块布局和每块的条目数仍按实际画布计算。
    public var usesLargeCoverMetrics: Bool { usesPadMetrics || isUnfoldedPhone }

    /// 铺开的网格在这块画布上怎么分列，见 `HomeGridPolicy`。
    public var grid: HomeGridCanvas {
        if isCompactHeight { return .compactHeight }
        if usesPadMetrics { return .pad }
        return width >= HomeGridCanvas.narrowMaximumWidth ? .wide : .narrow
    }
}
