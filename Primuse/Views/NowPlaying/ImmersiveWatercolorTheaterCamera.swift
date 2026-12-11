import CoreGraphics
import Foundation
import PrimuseKit

// MARK: - 镜头

/// 镜头：中心与缩放都挂在很软的弹簧上（缓推缓摇），鼓点给一下抖动，高潮那一下猛推。
struct ImmersiveTheaterCamera {
    var x = ImmersiveTheaterSpring(value: 800, stiffness: 7, damping: 5.3)
    var y = ImmersiveTheaterSpring(value: 450, stiffness: 7, damping: 5.3)
    var z = ImmersiveTheaterSpring(value: 1, stiffness: 7, damping: 5.3)
    var shake = 0.0
    var punch = 0.0
    var shakeX = 0.0
    var shakeY = 0.0
    var rotation = 0.0

    mutating func reset(x: Double, y: Double, z: Double) {
        self.x = ImmersiveTheaterSpring(value: x, stiffness: 7, damping: 5.3)
        self.y = ImmersiveTheaterSpring(value: y, stiffness: 7, damping: 5.3)
        self.z = ImmersiveTheaterSpring(value: z, stiffness: 7, damping: 5.3)
        shake = 0
        punch = 0
    }

    mutating func aim(x: Double, y: Double, z: Double) {
        self.x.target = x
        self.y.target = y
        self.z.target = z
    }

    mutating func impulse(_ strength: Double) {
        shake = min(14, shake + strength)
    }

    mutating func update(dt: Double, time: Double) {
        x.step(dt)
        y.step(dt)
        z.step(dt)
        shake *= exp(-dt / 0.12)
        punch *= exp(-dt / 0.16)
        let tick = Int((time * 30).rounded(.down))
        shakeX = (ImmersiveTheaterNoise.hash3(tick, 3, 1) - 0.5) * 2 * shake
        shakeY = (ImmersiveTheaterNoise.hash3(tick, 5, 2) - 0.5) * 2 * shake
        rotation = (ImmersiveTheaterNoise.hash3(tick, 7, 3) - 0.5) * 0.002 * shake
    }

    var zoom: Double { z.value * (1 + punch) }

    /// 世界 → 视口。`parallax` 小于 1 的是背景：推得少、摇得少、抖得轻。
    func matrix(world: ImmersiveTheaterWorld, scale: Double, parallax: Double) -> CGAffineTransform {
        let zoomed = parallax == 1 ? zoom : 1 + (zoom - 1) * 0.55
        let halfWidth = world.width / 2 / max(zoomed, 0.1)
        let halfHeight = world.height / 2 / max(zoomed, 0.1)
        let rect = world.backdropRect
        var centerX = Self.clamp(x.value, Double(rect.minX) + halfWidth + 10, Double(rect.maxX) - halfWidth - 10)
        var centerY = Self.clamp(y.value, Double(rect.minY) + halfHeight + 10, Double(rect.maxY) - halfHeight - 10)
        if parallax != 1 {
            centerX = world.width / 2 + (centerX - world.width / 2) * parallax
            centerY = world.height / 2 + (centerY - world.height / 2) * parallax
        }
        let shakeScale = parallax == 1 ? 1.0 : 0.6
        var matrix = CGAffineTransform(scaleX: scale, y: scale)
        matrix = ImmersiveTheaterPuppet.mul(matrix, CGAffineTransform(
            translationX: world.width / 2 + shakeX * shakeScale,
            y: world.height / 2 + shakeY * shakeScale
        ))
        matrix = ImmersiveTheaterPuppet.mul(matrix, CGAffineTransform(rotationAngle: rotation))
        matrix = ImmersiveTheaterPuppet.mul(matrix, CGAffineTransform(scaleX: zoomed, y: zoomed))
        return ImmersiveTheaterPuppet.mul(matrix, CGAffineTransform(translationX: -centerX, y: -centerY))
    }

    static func clamp(_ value: Double, _ low: Double, _ high: Double) -> Double {
        guard low <= high else { return (low + high) / 2 }
        return min(max(value, low), high)
    }
}

/// 墨线抖动、镜头抖动用的确定性打散（照原型的 hash3）。
enum ImmersiveTheaterNoise {
    static func hash3(_ a: Int, _ b: Int, _ c: Int) -> Double {
        var h = UInt32(truncatingIfNeeded: a) &* 0x27D4_EB2D
            ^ UInt32(truncatingIfNeeded: b) &* 0x1656_67B1
            ^ UInt32(truncatingIfNeeded: c) &* 0x9E37_79B1
        h ^= h >> 15
        h = h &* 0x85EB_CA6B
        h ^= h >> 13
        h = h &* 0xC2B2_AE35
        h ^= h >> 16
        return Double(h) / 4_294_967_296
    }

    /// -1…1。
    static func jitter(_ frame: Int, _ seed: Int, _ index: Int) -> Double {
        hash3(frame, seed, index) * 2 - 1
    }
}
