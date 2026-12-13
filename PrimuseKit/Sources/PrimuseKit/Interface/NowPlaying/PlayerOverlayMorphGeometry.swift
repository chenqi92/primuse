import CoreGraphics

public struct PlayerOverlayMorphGeometry {
    public let transform: CGAffineTransform
    /// 页面坐标里保留的高度（顶边对齐）。
    public let clipHeight: CGFloat
    public let cornerRadius: CGFloat
    public let roundsTopCornersOnly: Bool
    public let contentScale: CGFloat
    public let contentOpacity: Double
    public let cardFillOpacity: Double
    public let overallOpacity: Double
    public let backdropOpacity: Double
    public let coversContainerOpaque: Bool
    /// 全宽迷你条（iOS 18 标准标签栏）那一套：卡片从迷你条顶边整卡推上去，下层页面往后缩、封面从迷你条飞到大图位。
    public let isFullWidthSheet: Bool
    /// 从迷你条到整页的实际展开比例。拖动时弹簧进度仍是 1，手指的位移只在这里折算一次。
    public let sheetExpansion: CGFloat
    /// 大图向左下方收起时，上沿会经过把手的位置，先让出这段空间。
    public var grabberOpacity: CGFloat {
        isFullWidthSheet ? Self.smoothstep((sheetExpansion - 0.60) / 0.22) : 1
    }
    public var artworkEmphasis: CGFloat {
        isFullWidthSheet ? Self.smoothstep((sheetExpansion - 0.16) / 0.54) : 1
    }
    /// 交叉淡化时先对齐小图，卡片盖住底栏后再放大，避免同时露出两张错位的封面。
    public var artworkProgress: CGFloat {
        sheetExpansion * Self.smoothstep((sheetExpansion - 0.05) / 0.10)
    }
    /// 卡片本身的透明度：全宽那套在最前一小段里和迷你条交叉淡入；胶囊那套恒为 1（整体淡入淡出走 `overallOpacity`）。
    public let cardOpacity: Double
    /// 下层页面那层压暗的渐入：比卡片晚一点出现、早一点消失，迷你条那一块始终先由卡片接住。
    public let backgroundOpacity: Double
    /// 下层页面往后缩的程度：缩放（以顶边中点为锚）、顶边下移和上沿圆角。
    public let recessionScale: CGFloat
    public let recessionTopInset: CGFloat
    public let recessionCornerRadius: CGFloat

    public static func isFullWidthBar(capsule: CGRect, container: CGSize) -> Bool {
        let width = max(container.width, 1)
        return capsule.minX <= 2 && capsule.maxX >= width - 2
    }

    public init(progress t: CGFloat, offset: CGSize, capsule: CGRect, container: CGSize) {
        let width = max(container.width, 1)
        let height = max(container.height, 1)
        let fullWidthBar = Self.isFullWidthBar(capsule: capsule, container: container)

        let clamped = min(max(t, 0), 1)
        if fullWidthBar {
            // iOS 18 标准标签栏全宽迷你条：照经典 Apple Music，卡片从迷你条顶边整卡推上去（整屏大小、不裁底、不缩内容），
            // 最前一小段和迷你条交叉淡入；下层页面跟着卡片的高度往后缩、变暗、上沿带圆角。下拉跟手、松手收起走同一条轨迹，
            // 收起落回迷你条顶边，最后一小段淡回真的迷你条。
            let isCollapsed = t <= 0.0001
            let barTop = min(max(capsule.minY, 0), height)
            let tx = isCollapsed ? 0 : offset.width * t
            // 收着时卡片停在屏幕外、整体透明（同以前），不留在迷你条上。
            let travel = (barTop - offset.height) * t
            let ty = isCollapsed ? height : barTop - max(travel, 0)
            sheetExpansion = isCollapsed ? 0 : (barTop > 1 ? min(max(travel / barTop, 0), 1) : clamped)
            let stretch = ty < 0 ? (height - ty) / height : 1
            let frame = CGRect(x: tx, y: ty, width: width, height: height * stretch)

            transform = CGAffineTransform(a: 1, b: 0, c: 0, d: stretch, tx: tx, ty: ty)
            clipHeight = height
            let slidesSideways = abs(tx) >= 0.5
            let preferredRadius = slidesSideways ? 40 : Self.sheetCornerRadius * Self.smoothstep(sheetExpansion / 0.12)
            cornerRadius = isCollapsed ? 0 : Self.exposedCornerRadius(
                frame: frame,
                container: CGSize(width: width, height: height),
                preferredRadius: preferredRadius
            )
            roundsTopCornersOnly = !slidesSideways && ty >= 0
            contentScale = 1
            contentOpacity = 1
            cardFillOpacity = 0
            overallOpacity = isCollapsed ? 0 : 1
            isFullWidthSheet = true
            let card = isCollapsed ? 0 : Double(Self.smoothstep(sheetExpansion / Self.cardFadeSpan))
            cardOpacity = card
            let covers = !isCollapsed && card >= 0.999
                && frame.minX <= 0.5 && frame.minY <= 0.5
                && frame.maxX >= width - 0.5 && frame.maxY >= height - 0.5
            coversContainerOpaque = covers

            let background = isCollapsed || covers
                ? 0
                : Double(Self.smoothstep((sheetExpansion - Self.backgroundFadeDelay) / Self.backgroundFadeSpan))
            backgroundOpacity = background
            let recession = sheetExpansion
            recessionScale = 1 - Self.recessionDepth * recession
            recessionTopInset = Self.recessionTopGap * recession
            recessionCornerRadius = Self.sheetCornerRadius * Self.smoothstep(recession / 0.3)
            let sideways = min(max(1 - abs(tx) / width, 0), 1)
            backdropOpacity = background * Double(Self.recessionDim * min(recession, sideways))
            return
        }

        sheetExpansion = clamped
        if abs(t - 1) < 0.001 {
            // 铺满之后：拖动、横滑收起是平移；往上越过停靠位置时底边钉住、往上拉伸。
            // 展开冲过头（t > 1）不走这里，按下面的插值让卡片略大于屏幕。
            let stretch = offset.height < 0 ? (height - offset.height) / height : 1
            let frame = CGRect(x: offset.width, y: offset.height, width: width, height: height * stretch)
            transform = CGAffineTransform(a: 1, b: 0, c: 0, d: stretch, tx: offset.width, ty: offset.height)
            clipHeight = height
            cornerRadius = Self.exposedCornerRadius(
                frame: frame,
                container: CGSize(width: width, height: height),
                preferredRadius: 40
            )
            roundsTopCornersOnly = false
            contentScale = 1
            contentOpacity = 1
            cardFillOpacity = 0
            overallOpacity = 1
            coversContainerOpaque = frame.minX <= 0.5 && frame.minY <= 0.5
                && frame.maxX >= width - 0.5 && frame.maxY >= height - 0.5
            backdropOpacity = 0
            isFullWidthSheet = false
            cardOpacity = 1
            backgroundOpacity = 0
            recessionScale = 1
            recessionTopInset = 0
            recessionCornerRadius = 0
            return
        }

        func lerp(_ a: CGFloat, _ b: CGFloat, _ p: CGFloat) -> CGFloat { a + (b - a) * p }
        let vertical = Self.verticalProgress(t)
        let minX = lerp(capsule.minX, offset.width, t)
        let maxX = lerp(capsule.maxX, offset.width + width, t)
        let minY = lerp(capsule.minY, offset.height, vertical)
        let maxY = lerp(capsule.maxY, offset.height + height, vertical)
        let scale = max((maxX - minX) / width, 0.01)
        let frame = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: minX, ty: minY)
        clipHeight = max(maxY - minY, 0) / scale

        let capsuleRadius = min(capsule.height / 2, 28)
        cornerRadius = Self.exposedCornerRadius(
            frame: frame,
            container: CGSize(width: width, height: height),
            preferredRadius: capsuleRadius + (40 - capsuleRadius) * clamped
        ) / scale
        roundsTopCornersOnly = false
        contentScale = 1
        let revealed = Double(Self.smoothstep((clamped - 0.25) / 0.45))
        contentOpacity = revealed
        cardFillOpacity = revealed >= 0.999 ? 0 : 1
        let overall = Double(min(max(t / 0.12, 0), 1))
        overallOpacity = overall
        coversContainerOpaque = frame.minX <= 0.5 && frame.minY <= 0.5
            && frame.maxX >= width - 0.5 && frame.maxY >= height - 0.5
            && overall >= 0.999 && revealed >= 0.999
        backdropOpacity = 0
        isFullWidthSheet = false
        cardOpacity = 1
        backgroundOpacity = 0
        recessionScale = 1
        recessionTopInset = 0
        recessionCornerRadius = 0
    }

    /// 两端都是静止时的容器坐标，拖动与松手共用同一条轨迹。
    public func artworkFlightFrame(source: CGRect, destination target: CGRect) -> CGRect {
        let p = artworkProgress
        func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * p }
        return CGRect(
            x: lerp(source.minX, target.minX),
            y: lerp(source.minY, target.minY),
            width: lerp(source.width, target.width),
            height: lerp(source.height, target.height)
        )
    }

    public static func artworkFlightCornerRadius(progress t: CGFloat, source: CGFloat, destination: CGFloat) -> CGFloat {
        let p = min(max(t, 0), 1)
        return source + (destination - source) * p
    }

    /// 迷你条那一层的样子：卡片圆角、下层页面缩多少、顶边让出多少、压多暗，以及两段淡入的起止。
    static let sheetCornerRadius: CGFloat = 12
    static let recessionDepth: CGFloat = 0.075
    static let recessionTopGap: CGFloat = 10
    static let recessionDim: CGFloat = 0.32
    static let cardFadeSpan: CGFloat = 0.08
    static let backgroundFadeDelay: CGFloat = 0.04
    static let backgroundFadeSpan: CGFloat = 0.12

    private static func exposedCornerRadius(frame: CGRect, container: CGSize, preferredRadius: CGFloat) -> CGFloat {
        let exposure = max(frame.minX, frame.minY, container.width - frame.maxX, container.height - frame.maxY, 0)
        return preferredRadius * smoothstep(exposure / max(preferredRadius, 1))
    }

    private static func smoothstep(_ x: CGFloat) -> CGFloat {
        let v = min(max(x, 0), 1)
        return v * v * (3 - 2 * v)
    }

    private static func verticalProgress(_ t: CGFloat) -> CGFloat {
        let easeIn: CGFloat = 0.25
        let slope = 1 / (1 - easeIn / 2)
        let p = max(t, 0)
        return p < easeIn ? slope * p * p / (2 * easeIn) : slope * (p - easeIn / 2)
    }
}
