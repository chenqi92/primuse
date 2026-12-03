import CoreGraphics
import Foundation

/// 柔光卡片封面底下那一团光晕的位图:封面裁成居中方图缩到 24 像素,放在 48 像素见方的透明画布正中,
/// 整张做一次大半径高斯模糊、略提饱和度。颜色从封面边缘往外渐隐到透明,形状还是圆角卡片的样子。
///
/// 一首歌只算一次(调用方放在主线程外,结果按封面版本缓存);显示时只是把这张小图放大铺开,
/// 飞行、缩放途中不再做任何模糊。纯 CoreGraphics 加几轮数组运算,不依赖 Core Image。
public enum ArtworkCardGlowRenderer {
    /// 封面缩到多少像素见方。光晕本来就是糊的,再大看不出差别。
    public static let coverPixels = 24
    /// 画布边长:四周各留封面边长一半的透明边给光晕往外散。
    public static let canvasPixels = 48
    /// 画布比封面大几倍,绘制层按这个比例把位图铺得比卡片大。
    public static var canvasToCoverRatio: Double { Double(canvasPixels) / Double(coverPixels) }
    /// 高斯模糊的标准差占封面边长的比例:散得开,卡片外面一圈都是封面的颜色。
    public static let blurSigmaFraction = 0.16
    /// 饱和度放大倍数:模糊会把颜色搅灰,提一点回来光晕才像封面自己的颜色。
    public static let saturation = 1.35

    /// 按封面画一张光晕。封面读不出像素时返回 nil。
    public static func render(from image: CGImage) -> CGImage? {
        guard image.width > 0, image.height > 0 else { return nil }
        let side = min(image.width, image.height)
        let square = image.cropping(to: CGRect(
            x: (image.width - side) / 2,
            y: (image.height - side) / 2,
            width: side,
            height: side
        )) ?? image
        guard let cover = premultipliedPixels(of: square, side: coverPixels) else { return nil }
        return render(coverPixels: cover)
    }

    /// 没有封面(占位图)时用的一张:按一个纯色画,深色的就像一团柔和的阴影。
    public static func render(red: Double, green: Double, blue: Double) -> CGImage? {
        let count = coverPixels * coverPixels
        var cover = [Float](repeating: 0, count: count * 4)
        for index in 0..<count {
            cover[index * 4] = Float(min(max(red, 0), 1))
            cover[index * 4 + 1] = Float(min(max(green, 0), 1))
            cover[index * 4 + 2] = Float(min(max(blue, 0), 1))
            cover[index * 4 + 3] = 1
        }
        return render(coverPixels: cover)
    }

    /// 已经缩好的封面像素(预乘透明度的 RGBA,0…1,`coverPixels` 见方)做成光晕。
    static func render(coverPixels cover: [Float]) -> CGImage? {
        let canvas = canvasPixels
        let inset = (canvasPixels - coverPixels) / 2
        guard cover.count == coverPixels * coverPixels * 4 else { return nil }
        var pixels = [Float](repeating: 0, count: canvas * canvas * 4)
        for y in 0..<coverPixels {
            for x in 0..<coverPixels {
                let from = (y * coverPixels + x) * 4
                let to = ((y + inset) * canvas + x + inset) * 4
                for channel in 0..<4 { pixels[to + channel] = cover[from + channel] }
            }
        }
        let sigma = Double(coverPixels) * blurSigmaFraction
        pixels = blurred(pixels, side: canvas, sigma: sigma)
        saturate(&pixels, amount: Float(saturation))
        return image(from: pixels, side: canvas)
    }

    /// 按 `side` 见方取一张图的像素:预乘透明度的 RGBA,0…1,行从上往下。
    static func premultipliedPixels(of image: CGImage, side: Int) -> [Float]? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: side,
                  height: side,
                  bitsPerComponent: 8,
                  bytesPerRow: side * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = context.data else { return nil }
        let bytes = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        var pixels = [Float](repeating: 0, count: side * side * 4)
        for index in 0..<(side * side * 4) {
            pixels[index] = Float(bytes[index]) / 255
        }
        return pixels
    }

    /// 可分离的高斯模糊,画布外按透明算,光晕往外散时边缘自然淡到 0。
    static func blurred(_ pixels: [Float], side: Int, sigma: Double) -> [Float] {
        let radius = max(1, Int((sigma * 3).rounded(.up)))
        var kernel = (-radius...radius).map { offset -> Float in
            Float(exp(-Double(offset * offset) / (2 * sigma * sigma)))
        }
        let total = kernel.reduce(0, +)
        kernel = kernel.map { $0 / total }
        var horizontal = [Float](repeating: 0, count: pixels.count)
        for y in 0..<side {
            for x in 0..<side {
                var sum: (Float, Float, Float, Float) = (0, 0, 0, 0)
                for (tap, weight) in kernel.enumerated() {
                    let sx = x + tap - radius
                    guard sx >= 0, sx < side else { continue }
                    let index = (y * side + sx) * 4
                    sum.0 += pixels[index] * weight
                    sum.1 += pixels[index + 1] * weight
                    sum.2 += pixels[index + 2] * weight
                    sum.3 += pixels[index + 3] * weight
                }
                let index = (y * side + x) * 4
                horizontal[index] = sum.0
                horizontal[index + 1] = sum.1
                horizontal[index + 2] = sum.2
                horizontal[index + 3] = sum.3
            }
        }
        var vertical = [Float](repeating: 0, count: pixels.count)
        for y in 0..<side {
            for x in 0..<side {
                var sum: (Float, Float, Float, Float) = (0, 0, 0, 0)
                for (tap, weight) in kernel.enumerated() {
                    let sy = y + tap - radius
                    guard sy >= 0, sy < side else { continue }
                    let index = (sy * side + x) * 4
                    sum.0 += horizontal[index] * weight
                    sum.1 += horizontal[index + 1] * weight
                    sum.2 += horizontal[index + 2] * weight
                    sum.3 += horizontal[index + 3] * weight
                }
                let index = (y * side + x) * 4
                vertical[index] = sum.0
                vertical[index + 1] = sum.1
                vertical[index + 2] = sum.2
                vertical[index + 3] = sum.3
            }
        }
        return vertical
    }

    /// 去掉预乘后按亮度往外推颜色,再预乘回去。
    static func saturate(_ pixels: inout [Float], amount: Float) {
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = pixels[index + 3]
            guard alpha > 0.0001 else { continue }
            let r = pixels[index] / alpha
            let g = pixels[index + 1] / alpha
            let b = pixels[index + 2] / alpha
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            pixels[index] = min(max(luma + (r - luma) * amount, 0), 1) * alpha
            pixels[index + 1] = min(max(luma + (g - luma) * amount, 0), 1) * alpha
            pixels[index + 2] = min(max(luma + (b - luma) * amount, 0), 1) * alpha
        }
    }

    static func image(from pixels: [Float], side: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: side,
                  height: side,
                  bitsPerComponent: 8,
                  bytesPerRow: side * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let data = context.data else { return nil }
        let bytes = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        for index in 0..<(side * side * 4) {
            bytes[index] = UInt8((min(max(pixels[index], 0), 1) * 255).rounded())
        }
        return context.makeImage()
    }
}

/// 柔光卡片边缘那一圈羽化的蒙版:一张很小的九宫格图(四角是圆角加羽化,中间一格拉伸),
/// 拉到卡片多大都不糊、不用重画。最外沿留 `edgeAlpha` 的不透明度,往里 `featherWidth` 处变成全不透明。
public enum ArtworkCardFeatherMask {
    public struct NineSlice: @unchecked Sendable {
        public let image: CGImage
        /// 图片的点数比例(像素 / 点)。
        public let scale: Double
        /// 四边各有多少点不拉伸(圆角加羽化那一段)。
        public let capInset: Double
    }

    /// 离边缘往里 `distance` 点处的不透明度:smoothstep 过渡,起止两头都是平的。
    public static func alpha(distanceInside distance: Double, width: Double, edgeAlpha: Double) -> Double {
        let floor = min(max(edgeAlpha, 0), 1)
        guard distance > 0 else { return distance > -0.5 ? floor : 0 }
        guard width > 0 else { return 1 }
        let t = min(distance / width, 1)
        let eased = t * t * (3 - 2 * t)
        return floor + (1 - floor) * eased
    }

    /// 圆角 `cornerRadius`、羽化宽 `featherWidth`(都是点)的九宫格蒙版。
    public static func makeImage(
        cornerRadius: Double,
        featherWidth: Double,
        edgeAlpha: Double,
        scale: Double
    ) -> NineSlice? {
        let radius = max(0, cornerRadius.isFinite ? cornerRadius : 0)
        let feather = max(0, featherWidth.isFinite ? featherWidth : 0)
        let pixelScale = min(max(scale.isFinite ? scale : 1, 1), 3)
        let cap = (radius + feather).rounded(.up)
        let sidePoints = cap * 2 + 1
        let sidePixels = Int((sidePoints * pixelScale).rounded(.up))
        guard sidePixels > 0, sidePixels <= 1024,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: sidePixels,
                  height: sidePixels,
                  bitsPerComponent: 8,
                  bytesPerRow: sidePixels * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let data = context.data else { return nil }
        let bytes = data.bindMemory(to: UInt8.self, capacity: sidePixels * sidePixels * 4)
        let half = sidePoints / 2
        let pixelPoints = sidePoints / Double(sidePixels)
        for y in 0..<sidePixels {
            for x in 0..<sidePixels {
                let px = (Double(x) + 0.5) * pixelPoints - half
                let py = (Double(y) + 0.5) * pixelPoints - half
                let inside = -signedDistance(x: px, y: py, halfSide: half, radius: radius)
                let value = UInt8((alpha(distanceInside: inside, width: feather, edgeAlpha: edgeAlpha) * 255).rounded())
                let index = (y * sidePixels + x) * 4
                // 黑色乘透明度(预乘):做蒙版只看透明度。
                bytes[index] = 0
                bytes[index + 1] = 0
                bytes[index + 2] = 0
                bytes[index + 3] = value
            }
        }
        guard let image = context.makeImage() else { return nil }
        return NineSlice(image: image, scale: Double(sidePixels) / sidePoints, capInset: cap)
    }

    /// 点到圆角方形边缘的有符号距离,外面为正、里面为负。
    static func signedDistance(x: Double, y: Double, halfSide: Double, radius: Double) -> Double {
        let r = min(radius, halfSide)
        let qx = abs(x) - (halfSide - r)
        let qy = abs(y) - (halfSide - r)
        let outside = hypot(max(qx, 0), max(qy, 0))
        let inside = min(max(qx, qy), 0)
        return outside + inside - r
    }
}
