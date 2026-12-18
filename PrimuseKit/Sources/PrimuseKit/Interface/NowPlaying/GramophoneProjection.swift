import Foundation

/// 两块屏幕共用铰链原点和观察点。x 向右、y 向上、z 沿桌面朝向用户。
public struct GramophoneProjection: Sendable {
    public static let enabledKey = "primuse.player.duo.tabletop.gramophone"
    public static let trackingKey = "primuse.player.duo.tabletop.followViewpoint"

    /// 先由系统给出横向折痕，再判断桌面角度。离开时留一点余量，防止边界抖动反复切换。
    public static func isTabletop(degrees: Double, wasTabletop: Bool) -> Bool {
        (wasTabletop ? 65...138 : 70...133).contains(degrees)
    }

    public let eye: SIMD3<Float>
    public let angle: Float

    public init(viewpoint: SIMD2<Float>, degrees: Float) {
        let x = min(1, max(-1, viewpoint.x.isFinite ? viewpoint.x : 0))
        let y = min(1, max(-1, viewpoint.y.isFinite ? viewpoint.y : 0))
        eye = [x * 2.7, 5.9 + y * 1.65, 7.5]
        angle = min(135, max(70, degrees.isFinite ? degrees : 90)) * .pi / 180
    }

    /// 从眼睛穿过模型顶点的射线与屏幕相交。两侧都用相同的水平轴，
    /// 过铰链的射线无论落在哪一侧都得到同一横坐标和零高度。
    public func rows(table: Bool) -> (x: SIMD4<Float>, y: SIMD4<Float>, w: SIMD4<Float>) {
        let up: SIMD3<Float> = table ? [0, 0, -1] : [0, sin(angle), cos(angle)]
        let normal: SIMD3<Float> = [0, -up.z, up.y]
        let k = normal / (eye.y * normal.y + eye.z * normal.z)
        let x = SIMD3<Float>(1, 0, 0) - k * eye.x
        let y = up - k * (eye.y * up.y + eye.z * up.z)
        return (SIMD4(x, 0), SIMD4(y, 0), SIMD4(-k, 1))
    }

    public static func rotation(playingSeconds: Double) -> Float {
        let period = 1.8 // 33⅓ rpm
        return Float(playingSeconds.truncatingRemainder(dividingBy: period) / period) * 2 * .pi
    }

    /// 右侧斜视才显出刻字。扫光与唱片共享播放时钟，静止时光斑停在字面之外。
    public func engravingLight(playingSeconds: Double?) -> (reflection: Float, sweep: Float) {
        let x = max(0, min(1, (eye.x - 0.45) / 1.8))
        let reflection = 0.04 + 0.36 * x * x * (3 - 2 * x)
        guard let time = playingSeconds, time.isFinite else { return (reflection, -1) }
        let phase = time.truncatingRemainder(dividingBy: 12)
        return (reflection, Float(max(-1, min(2, (phase - 5.6) / 0.8))))
    }
}
