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
/// 再垫上两个下限。歌名以上完全透明,往上渐隐 `fadeLength` 那么长,看不出从哪一行开始。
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

    public let middleOpacity: Double
    public let bottomOpacity: Double

    public init(backdrop: PlayerBackdropScrim) {
        func clamped(_ value: Double, floor: Double) -> Double {
            min(0.92, max(floor, value.isFinite ? value : floor))
        }
        middleOpacity = clamped(backdrop.middleOpacity, floor: Self.minimumMiddleOpacity)
        bottomOpacity = max(middleOpacity, clamped(backdrop.bottomOpacity, floor: Self.minimumBottomOpacity))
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
