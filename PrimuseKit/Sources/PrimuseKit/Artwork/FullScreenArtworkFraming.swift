import Foundation

/// 播放页「全屏」封面的取景:封面等比铺满竖长的整屏,多出来的两侧裁掉。
///
/// 方图按锁屏全屏封面那一套取景(`LockScreenWallpaperSubjects`、`LockScreenWallpaperFocus.windowCenter`):
/// 从正中出发、保留原来的构图,只有人脸或主要物体会被裁出去时才挪,挪到刚好整块放进为止。
/// 长方形封面(竖版、横版的图)播放页整张铺进画面、居中裁(`UncroppedArtwork`),不在这里取景。
public enum FullScreenArtworkFraming {
    /// 封面铺满宽高比为 `windowAspect`(宽 ÷ 高)的画面时,画面中心落在封面上的哪一点(占封面宽高的比例)。
    public static func focus(
        imageWidth: Double,
        imageHeight: Double,
        windowAspect: Double,
        subjects: LockScreenWallpaperSubjects
    ) -> LockScreenWallpaperFocus {
        guard imageWidth.isFinite, imageHeight.isFinite, imageWidth > 0, imageHeight > 0,
              windowAspect.isFinite, windowAspect > 0,
              !ArtworkContentLayout.isRectangular(CGSize(width: imageWidth, height: imageHeight)) else {
            return .center
        }
        let kept = subjects.keptBounds
        // 方图铺满竖长的画面:高度占满,宽度只看得见 windowAspect 那么多;横长的画面反过来。
        return LockScreenWallpaperFocus(
            x: LockScreenWallpaperFocus.windowCenter(keeping: kept?.x, window: min(1, windowAspect)),
            y: LockScreenWallpaperFocus.windowCenter(keeping: kept?.y, window: min(1, 1 / windowAspect))
        )
    }

    /// 边长 `side` 的方形画面里取 `visibleWidth` × `visibleHeight` 那一块:中心尽量放在 `focus`(占边长的比例),
    /// 整块不出方形;比方形还宽(高)的那一边居中。播放页的封面层飞向歌词小封面途中,看得见的那一块
    /// 慢慢变成整张方图,偏出去的那一点跟着收回正中,不会跳。
    public static func window(
        side: Double,
        visibleWidth: Double,
        visibleHeight: Double,
        focus: LockScreenWallpaperFocus
    ) -> CGRect {
        guard side.isFinite, side > 0 else { return .zero }
        let width = visibleWidth.isFinite ? max(0, visibleWidth) : side
        let height = visibleHeight.isFinite ? max(0, visibleHeight) : side
        func origin(length: Double, center: Double) -> Double {
            let slack = side - length
            guard slack > 0 else { return slack / 2 }
            return min(max(center * side - length / 2, 0), slack)
        }
        return CGRect(
            x: origin(length: width, center: focus.x),
            y: origin(length: height, center: focus.y),
            width: width,
            height: height
        )
    }
}

/// 全屏封面下半部的渐变遮罩:歌名、进度条和按钮压在封面上,这一截垫一层播放页底色,封面再亮再花字也看得清。
///
/// 浓淡和背景图同一套规则(`PlayerBackdropScrimPolicy`:跟「背景浓淡」走,按封面下半部的亮度增减),
/// 再垫上两个下限;封面下半部很亮(深色外观)或很暗(浅色外观)时,歌名那一带再按文字的对比度往上提
/// (`legibleMiddleOpacity`),「背景浓淡」拉到最鲜艳也读得清。歌名以上完全透明,往上渐隐 `fadeLength`
/// 那么长,看不出从哪一行开始。
public struct FullScreenArtworkScrim: Equatable, Sendable {
    public struct Stop: Equatable, Sendable {
        /// 占整屏高度的比例,0 是顶。
        public let location: Double
        public let opacity: Double
    }

    /// 歌名上沿往上再渐隐这么长(占整屏高度)。
    public static let fadeLength = 0.2
    /// 歌名那一行与屏底至少这么浓。
    public static let minimumMiddleOpacity = 0.34
    public static let minimumBottomOpacity = 0.56

    /// 最浓到这么浓,封面总还透得出来。
    public static let maximumOpacity = 0.92
    /// 艺人那一行(次要文字)压在封面上至少要有的对比度。
    public static let secondaryTextContrast = 3.0
    /// 歌名(主要文字)的对比度:遮罩最浓也做得到时才要求,做不到时只保艺人那一行。
    public static let primaryTextContrast = 4.5

    public let middleOpacity: Double
    public let bottomOpacity: Double

    /// `isLight`、`lowerLuminance`(封面下半部的相对亮度)给了时,歌名那一带按文字对比度再提一次;没给时只垫下限。
    public init(backdrop: PlayerBackdropScrim, isLight: Bool = false, lowerLuminance: Double? = nil) {
        func clamped(_ value: Double, floor: Double) -> Double {
            min(Self.maximumOpacity, max(floor, value.isFinite ? value : floor))
        }
        middleOpacity = Self.legibleMiddleOpacity(
            clamped(backdrop.middleOpacity, floor: Self.minimumMiddleOpacity),
            isLight: isLight,
            lowerLuminance: lowerLuminance
        )
        bottomOpacity = max(middleOpacity, clamped(backdrop.bottomOpacity, floor: Self.minimumBottomOpacity))
    }

    /// 播放页压在封面上的字:底色、字色和主次两档的不透明度,同 App 里 `NowPlayingAppearance` 的标准对比度那一档
    /// (打开「增强对比度」时字更实,按这一档算是偏保守的)。
    public struct Ink: Equatable, Sendable {
        public let base: ThemeAccentContrastPolicy.RGB
        public let text: ThemeAccentContrastPolicy.RGB
        public let primaryOpacity: Double
        public let secondaryOpacity: Double

        public static let dark = Ink(
            base: .init(red: 0.035, green: 0.043, blue: 0.055), text: .white, primaryOpacity: 1, secondaryOpacity: 0.72
        )
        public static let light = Ink(
            base: .init(red: 0.94, green: 0.945, blue: 0.955), text: .black, primaryOpacity: 0.88, secondaryOpacity: 0.64
        )
    }

    /// 歌名那一带的浓度按文字对比度往上提:封面下半部当成相对亮度 `lowerLuminance` 的灰,遮罩(播放页底色)
    /// 以这个浓度盖在上面,艺人那一行要有 `secondaryTextContrast`、歌名要有 `primaryTextContrast`(最浓也做不到时
    /// 只保艺人那一行)。只提不降:已经够、没有亮度、或者再浓反而更糊(浅色外观下比底色还亮的封面)时原样返回。
    public static func legibleMiddleOpacity(_ middle: Double, isLight: Bool, lowerLuminance: Double?) -> Double {
        let middle = middle.isFinite ? min(max(middle, 0), maximumOpacity) : minimumMiddleOpacity
        guard let lowerLuminance, lowerLuminance.isFinite else { return middle }
        let cover = ThemeIconContrastPolicy.gray(withRelativeLuminance: lowerLuminance)
        let ink = isLight ? Ink.light : Ink.dark
        func contrast(_ opacity: Double, text textOpacity: Double) -> Double {
            textContrast(ink: ink, cover: cover, scrim: opacity, textOpacity: textOpacity)
        }
        func meets(_ opacity: Double, primary: Bool) -> Bool {
            contrast(opacity, text: ink.secondaryOpacity) >= secondaryTextContrast
                && (!primary || contrast(opacity, text: ink.primaryOpacity) >= primaryTextContrast)
        }
        guard contrast(maximumOpacity, text: ink.secondaryOpacity) > contrast(middle, text: ink.secondaryOpacity) else {
            return middle
        }
        let wantsPrimary = meets(maximumOpacity, primary: true)
        if meets(middle, primary: wantsPrimary) { return middle }
        guard meets(maximumOpacity, primary: wantsPrimary) else { return maximumOpacity }
        // 遮罩越浓,字和底的对比度越高(上面已经排除了反过来的情况),可以二分。
        var low = middle
        var high = maximumOpacity
        for _ in 0..<32 {
            let mid = (low + high) / 2
            if meets(mid, primary: wantsPrimary) {
                high = mid
            } else {
                low = mid
            }
        }
        return high
    }

    /// 字(`textOpacity` 那么实)压在「以 `scrim` 浓度盖了一层底色的封面」上的对比度。sRGB 数值线性混合,
    /// 同屏幕上半透明叠加的结果(`ThemeIconContrastPolicy.composite`)。
    public static func textContrast(
        ink: Ink, cover: ThemeAccentContrastPolicy.RGB, scrim: Double, textOpacity: Double
    ) -> Double {
        let ground = ThemeIconContrastPolicy.composite(ink.base, opacity: scrim, over: cover)
        return ThemeIconContrastPolicy.contrast(ink.text, opacity: textOpacity, over: ground)
    }

    /// 渐变的几个点。`contentTop` 是歌名上沿在整屏里的高度比例:往上一截按 smoothstep 取的点从 0 升到 `middle`,
    /// 歌名那里是 `middle`,屏底是 `bottom`。`middle`、`bottom` 由调用方给,飞向歌词小封面途中跟着收到 0。
    public static func stops(contentTop: Double, middle: Double, bottom: Double) -> [Stop] {
        func unit(_ value: Double) -> Double { value.isFinite ? min(max(value, 0), 1) : 0 }
        let top = contentTop.isFinite ? min(max(contentTop, 0.05), 0.95) : 0.6
        let start = max(0, top - fadeLength)
        let middle = unit(middle)
        let bottom = unit(bottom)
        let span = top - start
        return [
            Stop(location: 0, opacity: 0),
            Stop(location: start, opacity: 0),
            Stop(location: start + span * 0.25, opacity: middle * 0.156),
            Stop(location: start + span * 0.5, opacity: middle * 0.5),
            Stop(location: start + span * 0.75, opacity: middle * 0.844),
            Stop(location: top, opacity: middle),
            Stop(location: 1, opacity: bottom),
        ]
    }
}
