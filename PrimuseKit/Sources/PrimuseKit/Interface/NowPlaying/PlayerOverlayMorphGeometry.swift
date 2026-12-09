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

    public static func isFullWidthBar(capsule: CGRect, container: CGSize) -> Bool {
        let width = max(container.width, 1)
        return capsule.minX <= 2 && capsule.maxX >= width - 2
    }

    public init(progress t: CGFloat, offset: CGSize, capsule: CGRect, container: CGSize) {
        let width = max(container.width, 1)
        let height = max(container.height, 1)
        let fullWidthBar = Self.isFullWidthBar(capsule: capsule, container: container)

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
            roundsTopCornersOnly = fullWidthBar && abs(offset.width) < 0.5 && offset.height >= 0
            contentScale = 1
            contentOpacity = 1
            cardFillOpacity = 0
            overallOpacity = 1
            let covers = frame.minX <= 0.5 && frame.minY <= 0.5
                && frame.maxX >= width - 0.5 && frame.maxY >= height - 0.5
            coversContainerOpaque = covers
            if fullWidthBar, !covers {
                let openness = Self.screenOpenness(frame: frame, width: width, height: height)
                backdropOpacity = Double(0.28 * openness)
            } else {
                backdropOpacity = 0
            }
            return
        }

        func lerp(_ a: CGFloat, _ b: CGFloat, _ p: CGFloat) -> CGFloat { a + (b - a) * p }
        let clamped = min(max(t, 0), 1)

        if fullWidthBar {
            // iOS 18 标准标签栏全宽迷你条：对标经典 Apple Music 全宽底栏抽屉展开。
            // 顶边从迷你条顶沿顺滑上推并带连续大圆角，底边在前段迅速向下覆住标签栏，
            // 播放页内容与封面立即浮现并由 0.94 微缩舒展至 1.0，下层页面叠加轻量暗化景深。
            let vertical = Self.fullWidthVerticalProgress(t)
            let minX = lerp(capsule.minX, offset.width, t)
            let maxX = lerp(capsule.maxX, offset.width + width, t)
            let minY = lerp(capsule.minY, offset.height, vertical)
            let bottomCover = Self.smoothstep(min(max(t / 0.28, 0), 1))
            let maxY = lerp(capsule.maxY, offset.height + height, max(vertical, bottomCover))
            let scale = max((maxX - minX) / width, 0.01)
            let frame = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)

            transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: minX, ty: minY)
            clipHeight = max(maxY - minY, 0) / scale
            let liftRadius = 40 * Self.smoothstep(clamped / 0.14)
            cornerRadius = Self.exposedCornerRadius(
                frame: frame,
                container: CGSize(width: width, height: height),
                preferredRadius: liftRadius
            ) / scale
            roundsTopCornersOnly = abs(offset.width) < 0.5
            contentScale = 0.94 + 0.06 * min(max(vertical, 0), 1)
            let revealed = Double(Self.smoothstep((clamped - 0.02) / 0.28))
            contentOpacity = revealed
            cardFillOpacity = 1 - revealed
            let overall = Double(min(max(t / 0.08, 0), 1))
            overallOpacity = overall
            let covers = frame.minX <= 0.5 && frame.minY <= 0.5
                && frame.maxX >= width - 0.5 && frame.maxY >= height - 0.5
                && overall >= 0.999 && revealed >= 0.999
            coversContainerOpaque = covers
            let openness = Self.screenOpenness(frame: frame, width: width, height: height)
            backdropOpacity = covers ? 0 : Double(0.28 * openness * min(max(t / 0.12, 0), 1))
            return
        }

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
    }

    private static func screenOpenness(frame: CGRect, width: CGFloat, height: CGFloat) -> CGFloat {
        let verticalFraction = max(frame.minY, 0) / max(height * 0.85, 1)
        let horizontalFraction = abs(frame.minX) / width
        return min(max(1 - max(verticalFraction, horizontalFraction), 0), 1)
    }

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

    /// 全宽底栏起步更快（前 8% 短缓入后接直线），点按迷你条第一拍即有清晰上推响应，同时斜率连续。
    private static func fullWidthVerticalProgress(_ t: CGFloat) -> CGFloat {
        let easeIn: CGFloat = 0.08
        let slope = 1 / (1 - easeIn / 2)
        let p = max(t, 0)
        return p < easeIn ? slope * p * p / (2 * easeIn) : slope * (p - easeIn / 2)
    }
}
