#if os(tvOS)
import CoreGraphics
import PrimuseKit
import SwiftUI
import UIKit

/// 歌单卡片上的几样东西，各画成一张位图。
enum TVPlaylistCardPiece: Hashable, Sendable {
    /// 唱片封套的正面。
    case sleeve(TVPlaylistCardTone)
    /// 黑胶唱片，不带中间的圆标：所有歌单共用一张。
    case record
    /// 唱片中间的圆标。
    case label(TVPlaylistCardTone)
    /// 印刷碟片。
    case disc(TVPlaylistCardTone)

    /// 图四周留的透明边。影子落在里面；封套转过一个角度时纸边也在图里面，斜着的边不出锯齿。
    func margin(side: CGFloat) -> CGFloat {
        switch self {
        case .sleeve: (side * 0.12).rounded(.up)
        case .disc: (side * 0.1).rounded(.up)
        case .record, .label: 2
        }
    }
}

extension TVPlaylistCardTone {
    var paperColor: Color { Color(uiColor: UIColor(cgColor: TVPlaylistCardPainter.color(paper))) }
    var labelColor: Color { Color(uiColor: UIColor(cgColor: TVPlaylistCardPainter.color(label))) }
    static var inkColor: Color { Color(uiColor: UIColor(cgColor: TVPlaylistCardPainter.color(ink))) }
}

/// 画好的底图。每种颜色、每个尺寸只在后台画一次，存进已解码封面的缓存，跟着它一起按内存预算清。
@MainActor
enum TVPlaylistCardArtwork {
    struct Key: Hashable, Sendable {
        let piece: TVPlaylistCardPiece
        let side: CGFloat
        let scale: CGFloat
    }

    private static var painting: [Key: Task<UIImage?, Never>] = [:]

    static func cached(_ key: Key) -> UIImage? {
        TVDecodedArtworkCache.shared.image(forKey: cacheName(key))
    }

    /// 同一张图几张卡片一起要时只画一遍。
    static func image(_ key: Key) async -> UIImage? {
        if let image = cached(key) { return image }
        if let running = painting[key] { return await running.value }
        let task = Task.detached(priority: .userInitiated) {
            TVPlaylistCardPainter.image(key.piece, side: key.side, scale: key.scale)
        }
        painting[key] = task
        let image = await task.value
        painting[key] = nil
        if let image { TVDecodedArtworkCache.shared.store(image, forKey: cacheName(key)) }
        return image
    }

    private static func cacheName(_ key: Key) -> String {
        let piece: String = switch key.piece {
        case .sleeve(let tone): "sleeve-\(tone.paper)"
        case .record: "record"
        case .label(let tone): "label-\(tone.label)-\(tone.paper)"
        case .disc(let tone): "disc-\(tone.paper)"
        }
        return "playlist-card|\(piece)|\(key.side)@\(key.scale)"
    }
}

/// 卡片上的一张底图，占 `side` 见方，透明边伸在外面。还没画好时先用同色的形状顶着：卡片不空，位置也不动。
///
/// 退到后台、缓存清掉时手上这张也放掉，回到前台再画，放着歌时也一样。离开屏幕时不放：
/// 藏在别的标签后面的页面会放了又画、画了又放，停不下来。
struct TVPlaylistCardPieceView: View {
    let piece: TVPlaylistCardPiece
    let side: CGFloat
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase
    @State private var painted: (key: TVPlaylistCardArtwork.Key, image: UIImage)?

    var body: some View {
        let key = TVPlaylistCardArtwork.Key(piece: piece, side: side, scale: displayScale)
        let image: UIImage? = painted?.key == key ? painted?.image : TVPlaylistCardArtwork.cached(key)
        let isInBackground = scenePhase == .background
        ZStack {
            if let image {
                Image(uiImage: image)
            } else {
                standIn
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
        .task(id: isInBackground ? nil : key) {
            guard !isInBackground, painted?.key != key,
                  let image = await TVPlaylistCardArtwork.image(key), !Task.isCancelled else { return }
            painted = (key, image)
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseTVDecodedArtworkDidClear)) { _ in
            if isInBackground { painted = nil }
        }
    }

    @ViewBuilder
    private var standIn: some View {
        switch piece {
        case .sleeve(let tone):
            RoundedRectangle(cornerRadius: side * TVPlaylistCardPainter.sleeveCorner, style: .continuous).fill(tone.paperColor)
        case .record:
            Circle().fill(Color(white: 0.05))
        case .label(let tone):
            Circle().fill(tone.labelColor)
        case .disc(let tone):
            Circle().fill(tone.paperColor)
        }
    }
}

/// 把封套、唱片、圆标、碟片画成位图，在后台调用。光、压痕、纹路和影子都画进图里：
/// 卡片转动、滑出时只挪现成的图，不现算模糊和阴影。尺寸都按边长的比例，单位是点，从左上角往下画。
enum TVPlaylistCardPainter {
    /// 封套的圆角占边长的比例：纸板的角只磨掉一点。
    static let sleeveCorner: CGFloat = 0.018

    static func image(_ piece: TVPlaylistCardPiece, side: CGFloat, scale: CGFloat) -> UIImage? {
        guard side > 0, scale > 0, side * scale <= 2_048 else { return nil }
        let margin = piece.margin(side: side)
        let pixels = Int(((side + margin * 2) * scale).rounded(.up))
        guard let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }
        context.translateBy(x: 0, y: CGFloat(pixels))
        context.scaleBy(x: scale, y: -scale)
        let brush = Brush(context: context, scale: scale, face: CGRect(x: margin, y: margin, width: side, height: side))
        switch piece {
        case .sleeve(let tone): brush.sleeve(tone)
        case .record: brush.record()
        case .label(let tone): brush.label(tone)
        case .disc(let tone): brush.disc(tone)
        }
        return context.makeImage().map { UIImage(cgImage: $0, scale: scale, orientation: .up) }
    }

    static func color(_ rgb: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255, alpha: alpha)
    }

    private static func white(_ alpha: CGFloat) -> CGColor { color(0xFFFFFF, alpha) }
    private static func black(_ alpha: CGFloat) -> CGColor { color(0x000000, alpha) }
    private static var space: CGColorSpace { CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB() }

    private struct Brush {
        let context: CGContext
        let scale: CGFloat
        /// 要画的东西占的方块，不含透明边。
        let face: CGRect

        private var side: CGFloat { face.width }
        private var radius: CGFloat { face.width / 2 }
        private var farCorner: CGPoint { CGPoint(x: face.maxX, y: face.maxY) }

        // MARK: 几样东西

        /// 一块浅色纸板：左上受光，左边一道书脊，右边是开口，纸面上隐约顶出里面那张唱片的一圈印子。
        func sleeve(_ tone: TVPlaylistCardTone) {
            let corner = side * TVPlaylistCardPainter.sleeveCorner
            let board = CGPath(roundedRect: face, cornerWidth: corner, cornerHeight: corner, transform: nil)
            shadowed(blur: side * 0.075, drop: side * 0.03, opacity: 0.55) {
                context.setFillColor(color(tone.paper))
                context.addPath(board)
                context.fillPath()
            }
            context.saveGState()
            context.addPath(board)
            context.clip()
            shade(face, to: farCorner, [(0, white(0.26)), (0.42, white(0)), (0.42, black(0)), (1, black(0.09))])
            circle(side * 0.462, width: side * 0.006, black(0.045))
            circle(side * 0.456, width: side * 0.004, white(0.22))
            let spine = CGRect(x: face.minX, y: face.minY, width: side * 0.036, height: side)
            shade(spine, to: CGPoint(x: spine.maxX, y: spine.minY),
                  [(0, black(0.10)), (0.22, white(0.30)), (0.62, white(0.10)), (0.80, black(0.10)), (1, black(0))])
            let mouth = CGRect(x: face.maxX - side * 0.035, y: face.minY, width: side * 0.035, height: side)
            shade(mouth, to: CGPoint(x: mouth.maxX, y: mouth.minY), [(0, black(0)), (0.86, black(0.05)), (1, black(0.18))])
            let edge = max(1 / scale, side * 0.005)
            fill(CGRect(x: face.minX, y: face.minY, width: side, height: edge), white(0.35))
            fill(CGRect(x: face.minX, y: face.maxY - edge, width: side, height: edge), black(0.10))
            grain()
            context.restoreGState()
        }

        /// 黑胶：一圈圈的纹路、几道曲子之间的空白、对着的两道反光。中间留给圆标。
        func record() {
            disk(radius, color(0x0C0C0D))
            // 纹路的疏密按像素定：再细就糊成一片，1080p 的电视上还会出花纹。
            let step = 1.7 / scale
            let strengths: [CGFloat] = [0.03, 0.055, 0.02, 0.045]
            var groove = radius * 0.45
            var index = 0
            while groove < radius * 0.965 {
                circle(groove, width: step * 0.55, white(strengths[index % strengths.count]))
                groove += step
                index += 1
            }
            let gaps: [CGFloat] = [0.565, 0.67, 0.77, 0.87]
            for gap in gaps {
                circle(radius * gap, width: 1.7, black(0.85))
                circle(radius * gap + 1.2, width: 0.6, white(0.07))
            }
            light(from: radius * 0.4, to: radius * 0.985, [
                Beam(angle: 318, spread: 34, strength: 0.30), Beam(angle: 138, spread: 34, strength: 0.24),
                Beam(angle: 38, spread: 16, strength: 0.10), Beam(angle: 218, spread: 16, strength: 0.08),
            ])
            circle(radius * 0.978, width: 1.2, black(0.7))
            circle(radius - 0.6, width: 0.9, white(0.2))
        }

        func label(_ tone: TVPlaylistCardTone) {
            disk(radius, color(tone.label))
            context.saveGState()
            context.addEllipse(in: face)
            context.clip()
            shade(face, to: farCorner, [(0, white(0.24)), (0.5, white(0)), (0.5, black(0)), (1, black(0.16))])
            context.restoreGState()
            circle(radius - 0.4, width: 0.8, black(0.35))
            circle(radius * 0.8, width: 1, color(tone.paper, 0.75))
            disk(radius * 0.082, color(0x050505))
        }

        /// 印刷碟片：外圈露一道没印到的亮边，中间一圈透明塑料，圆心是孔，透出后面的页面。
        /// 影子四周一样深，碟片转一点也看不出来。
        func disc(_ tone: TVPlaylistCardTone) {
            let hub = radius * 0.225
            let hole = radius * 0.115
            let printed = radius * 0.976
            shadowed(blur: side * 0.08, drop: 0, opacity: 0.6) {
                context.setFillColor(color(0xB9BEC3))
                context.addPath(ring(from: hub, to: radius))
                context.fillPath(using: .evenOdd)
            }
            clipped(from: hub, to: radius) {
                shade(face, to: farCorner, [(0, white(1)), (0.5, color(0xB9BEC3)), (1, color(0xEDEFF0))])
            }
            clipped(from: hub, to: printed) {
                fill(face, color(tone.paper))
                shade(face, to: farCorner, [(0.1, white(0.28)), (0.5, white(0)), (0.5, black(0)), (0.95, black(0.10))])
            }
            light(from: hub, to: printed, [
                Beam(angle: 315, spread: 26, strength: 0.34), Beam(angle: 135, spread: 26, strength: 0.26),
                Beam(angle: 45, spread: 14, strength: 0.10), Beam(angle: 225, spread: 14, strength: 0.10),
            ])
            circle(printed, width: 0.8, black(0.14))
            clipped(from: hole, to: hub) {
                fill(face, white(0.2))
                shade(square(hub), to: CGPoint(x: face.midX + hub, y: face.midY + hub),
                      [(0, white(0.34)), (0.5, white(0.02)), (1, white(0.22))])
            }
            circle(hub + 0.4, width: 0.9, black(0.3))
            circle(hub - 0.9, width: 0.9, white(0.55))
            circle(hole + (hub - hole) * 0.42, width: 0.9, white(0.3))
            circle(hole, width: 1, white(0.65))
        }

        // MARK: 画笔

        private func color(_ rgb: UInt32, _ alpha: CGFloat = 1) -> CGColor { TVPlaylistCardPainter.color(rgb, alpha) }
        private func white(_ alpha: CGFloat) -> CGColor { TVPlaylistCardPainter.white(alpha) }
        private func black(_ alpha: CGFloat) -> CGColor { TVPlaylistCardPainter.black(alpha) }

        /// 以圆心为中心、半径 `radius` 的圆外面那个方块。
        private func square(_ radius: CGFloat) -> CGRect {
            CGRect(x: face.midX - radius, y: face.midY - radius, width: radius * 2, height: radius * 2)
        }

        private func ring(from inner: CGFloat, to outer: CGFloat) -> CGPath {
            let path = CGMutablePath()
            path.addEllipse(in: square(outer))
            path.addEllipse(in: square(inner))
            return path
        }

        private func fill(_ rect: CGRect, _ color: CGColor) {
            context.setFillColor(color)
            context.fill(rect)
        }

        private func disk(_ radius: CGFloat, _ color: CGColor) {
            context.setFillColor(color)
            context.fillEllipse(in: square(radius))
        }

        private func circle(_ radius: CGFloat, width: CGFloat, _ color: CGColor) {
            context.setStrokeColor(color)
            context.setLineWidth(width)
            context.strokeEllipse(in: square(radius))
        }

        private func clipped(from inner: CGFloat, to outer: CGFloat, _ draw: () -> Void) {
            context.saveGState()
            context.addPath(ring(from: inner, to: outer))
            context.clip(using: .evenOdd)
            draw()
            context.restoreGState()
        }

        /// 影子的偏移和模糊按位图坐标算（纵向朝上为正），不跟着上面的缩放走。
        private func shadowed(blur: CGFloat, drop: CGFloat, opacity: CGFloat, _ draw: () -> Void) {
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -drop * scale), blur: blur * scale, color: black(opacity))
            draw()
            context.restoreGState()
        }

        /// 从 `rect` 左上角往 `end` 渐变。
        private func shade(_ rect: CGRect, to end: CGPoint, _ stops: [(at: CGFloat, color: CGColor)]) {
            let colors = stops.map { $0.color }
            let locations = stops.map { $0.at }
            guard let gradient = CGGradient(colorsSpace: TVPlaylistCardPainter.space, colors: colors as CFArray,
                                            locations: locations) else { return }
            context.saveGState()
            context.clip(to: rect)
            context.drawLinearGradient(gradient, start: rect.origin, end: end,
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            context.restoreGState()
        }

        /// 从圆心散开的一道反光：正中间的方向（从右边起顺时针的度数）、往两边各散多少度、最亮时多白。
        private struct Beam {
            let angle: Double
            let spread: Double
            let strength: Double
        }

        /// 反光本来就是糊的：先画成一小张，再放大铺到环上，不用一个个像素去算。
        private func light(from inner: CGFloat, to outer: CGFloat, _ beams: [Beam]) {
            let size = 160
            var bytes = [UInt8](repeating: 0, count: size * size * 4)
            for row in 0..<size {
                for column in 0..<size {
                    let x = Double(column) + 0.5 - Double(size) / 2
                    let y = Double(row) + 0.5 - Double(size) / 2
                    let angle = atan2(y, x) * 180 / Double.pi
                    var brightness = 0.0
                    for beam in beams {
                        let distance = abs((angle - beam.angle).remainder(dividingBy: 360))
                        guard distance < beam.spread else { continue }
                        let nearness = 1 - distance / beam.spread
                        brightness += beam.strength * nearness * nearness * (3 - 2 * nearness)
                    }
                    let value = UInt8(min(255, brightness * 255))
                    let offset = (row * size + column) * 4
                    for channel in 0..<4 { bytes[offset + channel] = value }
                }
            }
            guard let image = bitmap(bytes, size: size) else { return }
            let target = square(outer)
            clipped(from: inner, to: outer) {
                context.interpolationQuality = .high
                // 整个画布是倒过来的，图要再倒一次才是正的。
                context.translateBy(x: 0, y: target.minY + target.maxY)
                context.scaleBy(x: 1, y: -1)
                context.draw(image, in: target)
            }
        }

        /// 纸的细纹：明暗差不到百分之二，近看才有，整面不会平得像一张色卡。
        private func grain() {
            let size = 96
            var bytes = [UInt8](repeating: 0, count: size * size * 4)
            var state: UInt32 = 0x9E37_79B9
            for pixel in 0..<(size * size) {
                state ^= state << 13
                state ^= state >> 17
                state ^= state << 5
                let level = Int(state & 0xFF) - 128
                // 亮的点叠白、暗的点叠黑；底是浅色，白的多叠一些才和黑的差得一样多。
                let alpha = UInt8(level < 0 ? -level * 4 / 128 : level * 20 / 127)
                bytes[pixel * 4 + 3] = alpha
                guard level > 0 else { continue }
                for channel in 0..<3 { bytes[pixel * 4 + channel] = alpha }
            }
            guard let tile = bitmap(bytes, size: size) else { return }
            let step = CGFloat(size) / scale
            context.saveGState()
            context.interpolationQuality = .none
            for x in stride(from: face.minX, to: face.maxX, by: step) {
                for y in stride(from: face.minY, to: face.maxY, by: step) {
                    context.draw(tile, in: CGRect(x: x, y: y, width: step, height: step))
                }
            }
            context.restoreGState()
        }

        /// `bytes` 是预乘过的 RGBA。
        private func bitmap(_ bytes: [UInt8], size: Int) -> CGImage? {
            guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
            return CGImage(
                width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4,
                space: TVPlaylistCardPainter.space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
            )
        }
    }
}
#endif
