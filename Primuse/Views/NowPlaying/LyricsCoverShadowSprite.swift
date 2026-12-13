import SwiftUI

struct LyricsArtworkShadow {
    var opacity: Double = 0
    var radius: CGFloat = 0
    var y: CGFloat = 0
    /// 只有有声内容封面的贴图阴影认它(书的暖色版式是褐色的);飞行封面那条按黑色画。
    var color: Color = .black
}

/// 有声内容大封面的阴影(#349)。点封面切到文字稿时封面一路飞向顶上的小封面,`.shadow` 每一帧都要把封面
/// 内容重画一遍再模糊;这里按封面停着时的边长画一张只有阴影的贴图(封面底下挖空),飞行和暂停缩小时
/// 贴图跟着封面等比缩放,阴影也跟着一起变小,不再每帧重做模糊。
struct LyricsCoverShadowSprite: ViewModifier {
    /// 封面停着时的边长;飞行途中的大小从这一层量。
    let side: CGFloat
    let cornerRadius: CGFloat
    let shadow: LyricsArtworkShadow

    private struct Geometry: Hashable {
        let side: CGFloat
        let cornerRadius: CGFloat

        func matchesShape(of other: Self) -> Bool {
            abs(cornerRadius / max(side, 1) - other.cornerRadius / max(other.side, 1)) < 0.0001
        }
    }

    private typealias Sprite = (image: CGImage, geometry: Geometry)

    @Environment(\.displayScale) private var displayScale
    /// 正在用的贴图和它按多大的边长画的。
    @State private var sprite: Sprite?

    private var renderScale: CGFloat { LyricsCoverShadowSpriteCache.renderScale(for: displayScale) }
    private var geometry: Geometry { Geometry(side: side, cornerRadius: cornerRadius) }

    func body(content: Content) -> some View {
        // 封面重新出现(从文字稿回来)时是新的一层,先拿画过的那张,不用等一拍才有阴影。
        let matchingSprite = sprite.flatMap { $0.geometry.matchesShape(of: geometry) ? $0 : nil }
        let cachedSprite = LyricsCoverShadowSpriteCache.cachedImage(
            side: side, cornerRadius: cornerRadius, shadow: shadow, scale: renderScale
        ).map { (image: $0, geometry: geometry) }
        // 圆角比例变了、新的那张还没画好时，先接着画手上这张，画好再换：不让阴影整个没了一阵再冒出来。
        let shown = matchingSprite ?? cachedSprite ?? sprite
        content
            .background {
                if let shown { spriteView(shown) }
            }
            .task(id: geometry) { await refresh() }
    }

    private func spriteView(_ sprite: Sprite) -> some View {
        GeometryReader { geometry in
            let scale = geometry.size.width / sprite.geometry.side
            let extent = (sprite.geometry.side + 2 * LyricsCoverShadowSpriteCache.padding(for: shadow)) * scale
            Image(decorative: sprite.image, scale: renderScale)
                .resizable()
                .frame(width: extent, height: extent)
                .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                .opacity(shadow.opacity)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 边长差得不多时直接缩放现有的这张;差得多(转屏、换版面)时等边长停稳再按新的重画,途中先缩放旧的。
    /// 画一张要做一次大半径模糊,在主线程上要几十毫秒:封面刚出现(展开播放页、从文字稿飞回来)
    /// 又没有画过的时,等飞行停下再画,画好淡入,不在动画中途卡一下(#361)。
    private func refresh() async {
        if let sprite, sprite.geometry.matchesShape(of: geometry),
           abs(side / sprite.geometry.side - 1) < 0.15 { return }
        let cached = LyricsCoverShadowSpriteCache.cachedImage(
            side: side, cornerRadius: cornerRadius, shadow: shadow, scale: renderScale
        )
        if cached == nil {
            try? await Task.sleep(for: .milliseconds(sprite == nil ? 450 : 250))
            guard !Task.isCancelled else { return }
        }
        guard let image = LyricsCoverShadowSpriteCache.image(
            side: side, cornerRadius: cornerRadius, shadow: shadow, scale: renderScale
        ) else { return }
        if sprite == nil, cached == nil {
            withAnimation(.easeOut(duration: 0.25)) { sprite = (image, geometry) }
        } else {
            sprite = (image, geometry)
        }
    }
}

@MainActor
enum LyricsCoverShadowSpriteCache {
    private struct Key: Hashable {
        let side: CGFloat
        let cornerRadius: CGFloat
        let radius: CGFloat
        let y: CGFloat
        let color: Color
        let scale: CGFloat
    }

    private static var images: [Key: CGImage] = [:]
    /// 最近用过的在后面;同时在用的只有一两张(大封面、转屏前后)。
    private static var recent: [Key] = []
    private static let capacity = 4

    /// 阴影是糊的,两倍分辨率就看不出差别,贴图小一半。
    static func renderScale(for displayScale: CGFloat) -> CGFloat {
        min(max(displayScale, 1), 2)
    }

    /// 阴影画出封面外多远:模糊半径的两倍半,再加上往下的偏移。
    static func padding(for shadow: LyricsArtworkShadow) -> CGFloat {
        (shadow.radius * 2.5 + abs(shadow.y)).rounded(.up)
    }

    static func cachedImage(side: CGFloat, cornerRadius: CGFloat, shadow: LyricsArtworkShadow, scale: CGFloat) -> CGImage? {
        images[key(side: side, cornerRadius: cornerRadius, shadow: shadow, scale: scale)]
    }

    static func image(side: CGFloat, cornerRadius: CGFloat, shadow: LyricsArtworkShadow, scale: CGFloat) -> CGImage? {
        guard side > 0, shadow.opacity > 0, shadow.radius > 0 else { return nil }
        let key = key(side: side, cornerRadius: cornerRadius, shadow: shadow, scale: scale)
        if let image = images[key] {
            recent.removeAll { $0 == key }
            recent.append(key)
            return image
        }
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let renderer = ImageRenderer(content: ZStack {
            shape
                .fill(Color.black)
                .shadow(color: shadow.color, radius: shadow.radius, y: shadow.y)
            // 封面底下挖空:封面淡入淡出时底下不会透出一块黑。往里缩一点挖,贴图分辨率低于屏幕时
            // 挖口的那半个像素不会在封面边上透出一道亮线(那一圈被封面盖着)。
            shape
                .inset(by: 1)
                .fill(Color.black)
                .blendMode(.destinationOut)
        }
        .frame(width: side, height: side)
        .padding(padding(for: shadow))
        .compositingGroup())
        renderer.scale = scale
        guard let image = renderer.cgImage else { return nil }
        return store(image, for: key)
    }

    #if os(iOS)
    /// 卡片的黑色阴影形状固定。后台一次性画好空心贴图，主线程只负责缓存和交付。
    static func cardShadow(side: CGFloat, cornerRadius: CGFloat, shadow: LyricsArtworkShadow, scale: CGFloat) async -> CGImage? {
        let key = key(side: side, cornerRadius: cornerRadius, shadow: shadow, scale: scale)
        if let image = images[key] { return image }
        let padding = padding(for: shadow)
        let blur = shadow.radius * 2 * scale
        let drop = shadow.y * scale
        let image = await Task.detached(priority: .utility) { () -> CGImage? in
            let pixels = Int(ceil((side + 2 * padding) * scale))
            guard let context = CGContext(
                data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            let rect = CGRect(x: padding, y: padding, width: side, height: side)
            let path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            context.scaleBy(x: scale, y: scale)
            context.saveGState()
            let black = CGColor(gray: 0, alpha: 1)
            context.setFillColor(black)
            context.setShadow(offset: CGSize(width: 0, height: -drop), blur: blur, color: black)
            context.addPath(path)
            context.fillPath()
            context.restoreGState()
            context.setBlendMode(.clear)
            let radius = max(0, cornerRadius - 1)
            context.addPath(CGPath(roundedRect: rect.insetBy(dx: 1, dy: 1),
                                   cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.fillPath()
            return context.makeImage()
        }.value
        guard !Task.isCancelled, let image else { return nil }
        return store(image, for: key)
    }
    #endif

    private static func store(_ image: CGImage, for key: Key) -> CGImage {
        if let cached = images[key] { return cached }
        images[key] = image
        recent.append(key)
        while recent.count > capacity {
            images[recent.removeFirst()] = nil
        }
        return image
    }

    private static func key(side: CGFloat, cornerRadius: CGFloat, shadow: LyricsArtworkShadow, scale: CGFloat) -> Key {
        Key(side: side, cornerRadius: cornerRadius, radius: shadow.radius, y: shadow.y, color: shadow.color, scale: scale)
    }
}
