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
    public let tracksCapsuleArtwork: Bool
    /// 从迷你条到整页的实际展开比例。拖动时弹簧进度仍是 1，手指的位移只在这里折算一次。
    public let sheetExpansion: CGFloat
    /// 大图向左下方收起时，上沿会经过把手的位置，先让出这段空间。全宽那套下拉时把手跟着卡片一直在，
    /// 松手收起到最后一段才随卡片落进迷你条淡掉。
    public var grabberOpacity: CGFloat {
        if pulledSheet { return Self.smoothstep((settle - 0.1) / 0.3) }
        if isFullWidthSheet { return Self.smoothstep((flight - 0.60) / 0.22) }
        return tracksCapsuleArtwork ? Self.smoothstep((sheetExpansion - 0.60) / 0.22) : 1
    }
    public var artworkEmphasis: CGFloat {
        if isFullWidthSheet { return Self.smoothstep((artworkProgress - 0.16) / 0.54) }
        return tracksCapsuleArtwork ? Self.smoothstep((sheetExpansion - 0.16) / 0.54) : 1
    }
    /// 松手后 offset 停在手指离开的位置，弹簧单独驱动剩余行程。
    private let barTop: CGFloat
    private let pullFraction: CGFloat
    private let flight: CGFloat
    /// 展开进度（0…1）。全宽那套下拉过的收起按它算封面落回缩略图走了多少。
    private let settle: CGFloat
    /// 全宽迷你条那套被手指拉下来过：拖着时封面原大跟着卡片走，松手后才飞回缩略图（同 Apple Music）。
    private var pulledSheet: Bool { isFullWidthSheet && pullFraction > 0 }
    /// 拉下来以后已经松手、正在收起：卡片渐渐透明，封面要离开卡片、不透明地落进缩略图。
    public var carriesArtworkAboveCard: Bool { pulledSheet && settle < 1 }
    public var artworkProgress: CGFloat {
        if isFullWidthSheet { return pulledSheet ? 1 - pulledLanding : flight }
        // 胶囊随长距离拖动收小，给缩略图留出接手的位置。
        let tuck = Self.smoothstep((pullFraction - 0.26) / 0.66)
        return flight * (1 - 0.2 * pullFraction) * (1 - tuck)
    }
    /// 松手时封面仍在原位。根据剩余行程换算进度，确保底栏开始回弹时封面已对齐缩略图。
    /// 起步比进度快 `landingPace` 倍：封面离缩略图比卡片离迷你条近，常见的下拉距离下松手那一刻两者速度相当，
    /// 甩下去时封面不会顿住。配速不超过 2，整段单调、不冲过缩略图。
    private var pulledLanding: CGFloat {
        let landingEnd = Self.stripHandoff / (1 - pullFraction)
        let s = min(max((settle - landingEnd) / (1 - landingEnd), 0), 1)
        return (1 - s) * (1 + (Self.landingPace - 1) * s)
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

    /// 普通拖动一比一跟手。长拖时整张卡片一起减速，给原尺寸封面留出空间。
    public static func sheetPull(_ distance: CGFloat, barTop: CGFloat) -> (offset: CGFloat, slope: CGFloat) {
        let start = barTop * 0.40
        guard distance > start, barTop > 1 else { return (distance, 1) }
        let extra = distance - start
        let span = barTop * 0.14
        let factor = span / (span + extra)
        return (start + extra * factor, factor * factor)
    }

    public init(progress t: CGFloat, offset: CGSize, capsule: CGRect, container: CGSize,
                hasCapsuleArtwork: Bool = false) {
        let width = max(container.width, 1)
        let height = max(container.height, 1)
        let fullWidthBar = Self.isFullWidthBar(capsule: capsule, container: container)

        let clamped = min(max(t, 0), 1)
        settle = clamped
        barTop = min(max(capsule.minY, 0), height)
        tracksCapsuleArtwork = hasCapsuleArtwork && !fullWidthBar && barTop > 1
            && abs(offset.width) < 0.5 && offset.height >= 0 && t <= 1
        if fullWidthBar {
            // 卡片始终以整屏大小平移，下层页面的缩放只跟随卡片的实际高度。
            let isCollapsed = t <= 0.0001
            let tx = isCollapsed ? 0 : offset.width * t
            // 收着时卡片停在屏幕外、整体透明（同以前），不留在迷你条上。
            let pull = Self.sheetPull(offset.height, barTop: barTop).offset
            let travel = (barTop - pull) * t
            let ty = isCollapsed ? height : barTop - max(travel, 0)
            sheetExpansion = isCollapsed ? 0 : (barTop > 1 ? min(max(travel / barTop, 0), 1) : clamped)
            pullFraction = barTop > 1 ? min(max(pull / barTop, 0), 1) : 0
            // 两张封面交叉淡化前先对齐，避免露出错位的重影。
            flight = clamped * Self.smoothstep((sheetExpansion - Self.stripHandoff) / 0.10)
            let stretch = ty < 0 ? (height - ty) / height : 1
            let frame = CGRect(x: tx, y: ty, width: width, height: height * stretch)

            transform = CGAffineTransform(a: 1, b: 0, c: 0, d: stretch, tx: tx, ty: ty)
            let slidesSideways = abs(tx) >= 0.5
            // 标签栏回到原位前，迷你条的标题和按钮就开始显现。
            let reveal = Self.smoothstep((sheetExpansion - 0.05) / 0.14)
            let bottom = capsule.maxY + (height - capsule.maxY) * reveal
            clipHeight = slidesSideways || ty <= 0 || isCollapsed ? height : max(0, bottom - ty)
            let recession = sheetExpansion * (2 - sheetExpansion) * reveal
            let pageRadius = Self.pageCornerRadius(width: width, height: height)
            recessionCornerRadius = pageRadius * Self.smoothstep(recession / 0.4)
            let preferredRadius = slidesSideways ? 40 : recessionCornerRadius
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
            // 下拉收起时先淡出卡片，封面独立落回迷你条。
            let fadeEnd = pullFraction > 0 ? Self.pulledCardFadeSpan : Self.stripHandoff
            let card = Double(Self.smoothstep((sheetExpansion - 0.01) / (fadeEnd - 0.01)))
            cardOpacity = card
            let covers = !isCollapsed && card >= 0.999
                && frame.minX <= 0.5 && frame.minY <= 0.5
                && frame.maxX >= width - 0.5 && frame.maxY >= height - 0.5
            coversContainerOpaque = covers

            let background = isCollapsed || covers
                ? 0
                : Double(Self.smoothstep((sheetExpansion - Self.stripHandoff) / Self.backgroundFadeSpan))
            backgroundOpacity = background
            recessionScale = 1 - Self.recessionDepth * recession
            recessionTopInset = Self.recessionTopGap * recession
            let sideways = min(max(1 - abs(tx) / width, 0), 1)
            backdropOpacity = background * Double(Self.recessionDim * min(sheetExpansion, sideways))
            return
        }

        // 胶囊横向随进度伸缩，纵向起步更慢。封面沿同一条纵向曲线走，避免顶边裁掉封面。
        pullFraction = tracksCapsuleArtwork ? min(offset.height / barTop, 1) : 0
        sheetExpansion = clamped * (1 - pullFraction)
        let vertical = Self.verticalProgress(t)
        flight = (tracksCapsuleArtwork ? vertical : clamped) * Self.smoothstep((sheetExpansion - 0.05) / 0.10)
        if !tracksCapsuleArtwork && abs(t - 1) < 0.001 {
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
        let horizontal = t * (1 - pullFraction)
        let rise = vertical * (1 - pullFraction)
        let y = tracksCapsuleArtwork ? 0 : offset.height
        let minX = lerp(capsule.minX, offset.width, horizontal)
        let maxX = lerp(capsule.maxX, offset.width + width, horizontal)
        let minY = lerp(capsule.minY, y, rise)
        let maxY = lerp(capsule.maxY, y + height, rise)
        let scale = max((maxX - minX) / width, 0.01)
        let frame = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: minX, ty: minY)
        clipHeight = max(maxY - minY, 0) / scale

        let capsuleRadius = min(capsule.height / 2, 28)
        cornerRadius = Self.exposedCornerRadius(
            frame: frame,
            container: CGSize(width: width, height: height),
            preferredRadius: capsuleRadius + (40 - capsuleRadius) * sheetExpansion
        ) / scale
        roundsTopCornersOnly = false
        contentScale = 1
        let revealed = Double(Self.smoothstep((sheetExpansion - 0.25) / 0.45))
        contentOpacity = revealed
        cardFillOpacity = revealed >= 0.999 ? 0 : 1
        let overall = Double(min(sheetExpansion / 0.12, 1))
        overallOpacity = overall
        coversContainerOpaque = frame.minX <= 0.5 && frame.minY <= 0.5
            && frame.maxX >= width - 0.5 && frame.maxY >= height - 0.5
            && overall >= 0.999 && revealed >= 0.999
        // 底栏跟随标签页一起缩放，等卡片盖住真实缩略图再移动下层页面。
        let depth = tracksCapsuleArtwork ? Self.smoothstep((sheetExpansion - 0.12) / 0.88) : 0
        backdropOpacity = coversContainerOpaque ? 0 : Double(depth * 0.14)
        isFullWidthSheet = false
        cardOpacity = 1
        backgroundOpacity = 0
        recessionScale = 1 - 0.035 * depth
        recessionTopInset = 8 * depth
        recessionCornerRadius = 26 * depth
    }

    /// 拖动时封面留在卡片中线。松手后从当前姿态转向缩略图，向下甩时先延续纵向速度。
    /// 全宽迷你条那套：拖着时封面原大、停在卡片里本来的位置；松手后从那里直接收向缩略图，大小与位置走同一条进度。
    public func artworkFlightFrame(source: CGRect, destination target: CGRect) -> CGRect {
        if pulledSheet {
            let held = target.offsetBy(dx: 0, dy: pullFraction * barTop)
            let landing = pulledLanding
            if landing == 0 { return held }
            if landing == 1 { return source }
            func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * landing }
            let width = lerp(held.width, source.width)
            let height = lerp(held.height, source.height)
            return CGRect(x: lerp(held.midX, source.midX) - width / 2, y: lerp(held.midY, source.midY) - height / 2,
                          width: width, height: height)
        }
        guard flight > 0 else { return source }
        let size = artworkProgress
        let width = source.width + (target.width - source.width) * size
        let height = source.height + (target.height - source.height) * size
        let turn = Self.smoothstep(pullFraction / 0.12)
        let tuck = isFullWidthSheet ? 0 : Self.smoothstep((pullFraction - 0.46) / 0.46)
        let horizontal = flight * (1 + turn * (1 - flight)) * (1 - tuck)
        let x = source.midX + (target.midX - source.midX) * horizontal

        let travel = source.midY - target.midY
        let pull = pullFraction * barTop
        // 先等距下移，靠近底部时匀减速到缩略图中心。两段在交点同速，深拉也不会越过落点。
        let stop = min(barTop * 0.95, 2 * travel)
        let brake = 2 * travel - stop
        let remaining: CGFloat
        if isFullWidthSheet || pull <= brake || stop <= brake {
            remaining = travel - pull
        } else {
            let distance = max(0, stop - pull)
            remaining = distance * distance / (2 * (stop - brake))
        }
        let carry = turn * min(0.85, max(0, (barTop - pull) / max(remaining, 1) - 1))
        let y = source.midY - remaining * flight * (1 - carry * (1 - flight))
        return CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
    }

    public static func artworkFlightCornerRadius(progress t: CGFloat, source: CGFloat, destination: CGFloat) -> CGFloat {
        let p = min(max(t, 0), 1)
        return source + (destination - source) * p
    }

    /// 迷你条那一层的样子：卡片圆角、下层页面缩多少、顶边让出多少、压多暗，以及两段淡入的起止。
    static let recessionDepth: CGFloat = 0.12
    static let recessionTopGap: CGFloat = 18
    static let recessionDim: CGFloat = 0.32
    /// 收起时两张封面对齐、真实迷你条开始接手的展开比例。
    public static let stripHandoff: CGFloat = 0.07
    static let pulledCardFadeSpan: CGFloat = 0.26
    static let backgroundFadeSpan: CGFloat = 0.12
    static let landingPace: CGFloat = 1.75

    /// 下层页面后缩时上沿的圆角，卡片上沿用同一个值。
    static func pageCornerRadius(width: CGFloat, height: CGFloat) -> CGFloat {
        min(40, min(width, height) * 0.09)
    }

    private static func exposedCornerRadius(frame: CGRect, container: CGSize, preferredRadius: CGFloat) -> CGFloat {
        let exposure = max(frame.minX, frame.minY, container.width - frame.maxX, container.height - frame.maxY, 0)
        return preferredRadius * smoothstep(exposure / max(preferredRadius, 1))
    }

    private static func smoothstep(_ x: CGFloat) -> CGFloat {
        let v = min(max(x, 0), 1)
        return v * v * (3 - 2 * v)
    }

    private static let easeIn: CGFloat = 0.25
    private static let verticalSlope: CGFloat = 1 / (1 - easeIn / 2)

    /// 松手时胶囊纵向曲线的斜率大于 1，按斜率折算，卡片顶边才能接住手指的实际速度。
    public static func dismissalProgressVelocity(downwardSpeed: CGFloat, remainingDistance: CGFloat,
                                                 fullWidth: Bool) -> CGFloat {
        let slope = fullWidth ? 1 : verticalSlope
        return -min(max(0, downwardSpeed) / (max(remainingDistance, 1) * slope), 14)
    }

    private static func verticalProgress(_ t: CGFloat) -> CGFloat {
        let p = max(t, 0)
        return p < easeIn ? verticalSlope * p * p / (2 * easeIn) : verticalSlope * (p - easeIn / 2)
    }
}
