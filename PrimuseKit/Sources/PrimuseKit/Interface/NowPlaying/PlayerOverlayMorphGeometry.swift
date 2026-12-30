import CoreGraphics

public struct PlayerOverlayMorphGeometry {
    /// 屏幕本身：顶部安全区多高、四角多圆（点）。直角屏、查不到圆角时 `cornerRadius` 给 0。
    public struct Screen: Equatable, Sendable {
        public var topInset: CGFloat
        public var cornerRadius: CGFloat

        public init(topInset: CGFloat = 0, cornerRadius: CGFloat = 0) {
            self.topInset = topInset
            self.cornerRadius = cornerRadius
        }
    }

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
    /// 全宽那套卡片顶边所在的高度。手指拉多少就走多少，快甩时会冲过迷你条再弹回来。
    public let cardTop: CGFloat
    /// 全宽那套：0 是播放页，1 是迷你条。卡片的颜色、封面、条上的内容和标签栏都按它过渡，不看卡片停在哪：
    /// 甩得再快，变成迷你条这一段也是同样的快慢。
    public let blend: CGFloat
    /// 全宽那套竖着动时迷你条骑在卡片顶边，两者是同一块。横滑收起时卡片往旁边走，迷你条留在原处。
    public let carriesStrip: Bool
    /// 条上的标题与按钮：一松手就在卡片顶边显出来，升到高处再淡掉，不压在状态栏上。
    public let stripOpacity: Double
    /// 大图向左下方收起时，上沿会经过把手的位置，先让出这段空间。全宽那套拖着时把手跟着卡片一直在，
    /// 松手后随播放页一起淡掉。
    public var grabberOpacity: CGFloat {
        if isFullWidthSheet { return Self.smoothstep((1 - blend - 0.35) / 0.4) }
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
    /// 卡片半透明的那一段，封面要离开卡片、不透明地落进缩略图。
    public var carriesArtworkAboveCard: Bool { carriesStrip && blend > 0 }
    public var artworkProgress: CGFloat {
        if isFullWidthSheet {
            // 早一点点到位：封面先和缩略图对齐，再由真的缩略图接手，换的那一下看不出来。
            return min(max((1 - blend - Self.artworkLanding) / (1 - Self.artworkLanding), 0), 1)
        }
        // 胶囊随长距离拖动收小，给缩略图留出接手的位置。
        let tuck = Self.smoothstep((pullFraction - 0.26) / 0.66)
        return flight * (1 - 0.2 * pullFraction) * (1 - tuck)
    }
    /// 卡片本身的透明度：全宽那套渐渐透出垫在下面的迷你条磨砂底；胶囊那套恒为 1（整体淡入淡出走 `overallOpacity`）。
    public let cardOpacity: Double
    /// 下层页面往后缩的程度：缩放（以顶边中点为锚）、顶边下移和上沿圆角。
    public let recessionScale: CGFloat
    public let recessionTopInset: CGFloat
    public let recessionCornerRadius: CGFloat

    /// Duo 内屏横握时，整页已在内容里给底部安全区留白。外层提议的高度在这段留白内
    /// 变化时，内容和裁剪都贴着当前窗口，避免两栏跟着伸缩。
    public static func canvasSize(
        proposed: CGSize, window: CGSize, bottomInset: CGFloat, isExpandedPhone: Bool
    ) -> CGSize {
        guard isExpandedPhone, window.width > window.height, window.height > 0,
              proposed.width > proposed.height, proposed.height > 0,
              abs(proposed.width - window.width) <= 1,
              bottomInset.isFinite, bottomInset > 0,
              abs(proposed.height - window.height) <= bottomInset else { return proposed }
        return CGSize(width: proposed.width, height: window.height)
    }

    public static func isFullWidthBar(capsule: CGRect, container: CGSize) -> Bool {
        let width = max(container.width, 1)
        return capsule.minX <= 2 && capsule.maxX >= width - 2
    }

    /// `blend` 不给时照 `t` 算：展开就是这样。`screen` 只有全宽那套用到。
    public init(progress t: CGFloat, offset: CGSize, capsule: CGRect, container: CGSize,
                hasCapsuleArtwork: Bool = false, blend: CGFloat? = nil, screen: Screen = Screen()) {
        let width = max(container.width, 1)
        let height = max(container.height, 1)
        let fullWidthBar = Self.isFullWidthBar(capsule: capsule, container: container)

        let clamped = min(max(t, 0), 1)
        barTop = min(max(capsule.minY, 0), height)
        tracksCapsuleArtwork = hasCapsuleArtwork && !fullWidthBar && barTop > 1
            && abs(offset.width) < 0.5 && offset.height >= 0 && t <= 1
        if fullWidthBar {
            // 卡片始终以整屏大小平移，下层页面的缩放只跟随卡片的实际高度。
            let isCollapsed = t <= 0.0001
            let tx = isCollapsed ? 0 : offset.width * t
            let slidesSideways = abs(tx) >= 0.5
            let top = isCollapsed ? barTop : barTop + (offset.height - barTop) * t
            // 收着时卡片停在屏幕外、整体透明（同以前），不留在迷你条上。
            let ty = isCollapsed ? height : top
            let expansion = isCollapsed ? 0 : (barTop > 1 ? min(max(1 - top / barTop, 0), 1) : clamped)
            let mix = isCollapsed ? 1 : slidesSideways ? 0 : min(max(blend ?? 1 - t, 0), 1)
            let rides = !isCollapsed && !slidesSideways
            sheetExpansion = expansion
            cardTop = top
            self.blend = mix
            carriesStrip = rides
            pullFraction = 0
            flight = 0
            let stretch = ty < 0 ? (height - ty) / height : 1
            let frame = CGRect(x: tx, y: ty, width: width, height: height * stretch)

            transform = CGAffineTransform(a: 1, b: 0, c: 0, d: stretch, tx: tx, ty: ty)
            // 标签栏顶着卡片的底边升降。条冲过头时跟着往下让，两样不叠在一起。
            let barBottom = min(max(capsule.maxY, barTop), height)
            let tabBarDrop = max((height - barBottom) * Self.smoothstep((1 - mix - 0.08) / 0.87), top - barTop)
            clipHeight = slidesSideways || ty <= 0 || isCollapsed ? height : max(0, barBottom + tabBarDrop - ty)

            // 背后的页面全程匀速后退，顶上让到安全区下沿。露出来的黑边上，状态栏的字由系统自己换成白的。
            recessionScale = 1 - Self.recessionDepth * expansion
            recessionTopInset = max(screen.topInset, Self.minimumRecessionGap) * expansion
            if screen.cornerRadius > 0 {
                // 铺满时正好贴着屏幕的角，拉开第一下就是圆的，不会被屏幕切掉；越往下越小，到迷你条收成直角。
                recessionCornerRadius = screen.cornerRadius * recessionScale
                cornerRadius = slidesSideways ? screen.cornerRadius : rides && top > 0 ? screen.cornerRadius * expansion : 0
            } else {
                let soft = min(40, min(width, height) * 0.09)
                recessionCornerRadius = soft * Self.smoothstep(expansion / 0.4)
                cornerRadius = isCollapsed ? 0 : Self.exposedCornerRadius(
                    frame: frame,
                    container: CGSize(width: width, height: height),
                    preferredRadius: slidesSideways ? 40 : recessionCornerRadius
                )
            }
            roundsTopCornersOnly = !slidesSideways && ty >= 0
            contentScale = 1
            contentOpacity = 1
            cardFillOpacity = 0
            overallOpacity = isCollapsed ? 0 : 1
            isFullWidthSheet = true
            let card = isCollapsed ? 0 : Double(1 - Self.smoothstep((mix - 0.15) / 0.85))
            cardOpacity = card
            stripOpacity = rides
                ? Double(Self.smoothstep(mix / 0.1) * (1 - Self.smoothstep((expansion - 0.4) / 0.45)))
                : 0
            let covers = !isCollapsed && card >= 0.999
                && frame.minX <= 0.5 && frame.minY <= 0.5
                && frame.maxX >= width - 0.5 && frame.maxY >= height - 0.5
            coversContainerOpaque = covers
            let sideways = min(max(1 - abs(tx) / width, 0), 1)
            backdropOpacity = isCollapsed || covers ? 0 : Double(Self.recessionDim * min(expansion, sideways))
            return
        }

        self.blend = 1 - clamped
        cardTop = offset.height
        carriesStrip = false
        stripOpacity = 0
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
        recessionScale = 1 - 0.035 * depth
        recessionTopInset = 8 * depth
        recessionCornerRadius = 26 * depth
    }

    /// 贴边大图和歌词页没有独立飞行的封面。内容与卡片一起淡出，避免最后只剩底色遮住迷你条。
    public func surfaceOpacity(hasFlyingArtwork: Bool) -> (content: Double, overall: Double) {
        guard !isFullWidthSheet, !hasFlyingArtwork else { return (contentOpacity, overallOpacity) }
        return (1, min(overallOpacity, Double(Self.smoothstep(sheetExpansion / 0.42))))
    }

    /// 拖动时封面留在卡片中线。松手后从当前姿态转向缩略图，向下甩时先延续纵向速度。
    /// 全宽迷你条那套：封面在卡片里从大图位收向顶边那条迷你条上的缩略图，两头都跟着卡片走，拖着时停在原位、原大。
    public func artworkFlightFrame(source: CGRect, destination target: CGRect) -> CGRect {
        if isFullWidthSheet {
            let reach = artworkProgress
            let small = source.offsetBy(dx: 0, dy: cardTop - barTop)
            let large = target.offsetBy(dx: 0, dy: cardTop)
            if reach <= 0 { return small }
            if reach >= 1 { return large }
            func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * reach }
            let width = lerp(small.width, large.width)
            let height = lerp(small.height, large.height)
            return CGRect(x: lerp(small.midX, large.midX) - width / 2, y: lerp(small.midY, large.midY) - height / 2,
                          width: width, height: height)
        }
        guard flight > 0 else { return source }
        let size = artworkProgress
        let width = source.width + (target.width - source.width) * size
        let height = source.height + (target.height - source.height) * size
        let turn = Self.smoothstep(pullFraction / 0.12)
        let tuck = Self.smoothstep((pullFraction - 0.46) / 0.46)
        let horizontal = flight * (1 + turn * (1 - flight)) * (1 - tuck)
        let x = source.midX + (target.midX - source.midX) * horizontal

        let travel = source.midY - target.midY
        let pull = pullFraction * barTop
        // 先等距下移，靠近底部时匀减速到缩略图中心。两段在交点同速，深拉也不会越过落点。
        let stop = min(barTop * 0.95, 2 * travel)
        let brake = 2 * travel - stop
        let remaining: CGFloat
        if pull <= brake || stop <= brake {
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

    /// 下层页面在播放页铺满时缩多少、顶上至少让出多少（没有安全区时）、压多暗。
    static let recessionDepth: CGFloat = 0.09
    static let minimumRecessionGap: CGFloat = 18
    static let recessionDim: CGFloat = 0.32
    /// 全宽那套封面比卡片早这么多对齐缩略图。
    static let artworkLanding: CGFloat = 0.04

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
    public static func dismissalProgressVelocity(downwardSpeed: CGFloat, remainingDistance: CGFloat) -> CGFloat {
        -min(max(0, downwardSpeed) / (max(remainingDistance, 1) * verticalSlope), 14)
    }

    private static func verticalProgress(_ t: CGFloat) -> CGFloat {
        let p = max(t, 0)
        return p < easeIn ? verticalSlope * p * p / (2 * easeIn) : verticalSlope * (p - easeIn / 2)
    }
}
