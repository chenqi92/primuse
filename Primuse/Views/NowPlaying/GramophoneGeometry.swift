#if os(iOS)
import simd
import Foundation

/// 留声机多纪元 3D 程序化几何：
/// - `shared`（阴影、可升降变形底座、中央转盘与黑胶盘面）在四个纪元间连续变形不断裂；
/// - `horn`（古典 12 瓣大喇叭与鹅颈唱臂）、`vintageArm`（复古镀铬弧臂）、
///   `studioDeck`（直驱 S 形配重臂与调速推子）、`modernDeck`（现代碳纤维直臂与亚克力支座）
///   各自拥有独立索引区间，按演变权重平滑收放与绘制。
nonisolated struct GramophoneGeometry {
    typealias Point = SIMD3<Float>

    struct Vertex {
        /// `xyz` 为模型坐标，`w` 为材质编号 `Surface.rawValue`。
        var position: SIMD4<Float>
        /// `xyz` 为法线，`w` 为部件变形角色 `PartRole.rawValue`。
        var normal: SIMD4<Float>
        /// `xy` 为局部 UV，`z` 为底座高度归一化系数 `0...1`（底座随纪元压薄时按比例缩放），`w` 保留。
        var parameters: SIMD4<Float>
    }

    enum Surface: Int {
        case cabinet = 0
        case brass = 1
        case ebony = 2
        case bell = 3
        case record = 4
        case silver = 5
        case grille = 6
        case shadow = 7
        case platterRim = 8
        case carbon = 9
    }

    enum PartRole: Int {
        case fixed = 0
        /// 底座与箱体：高度随 `plinthScale` 连续压缩，从高木箱变为薄悬浮亚克力板。
        case cabinetBody = 1
        /// 转盘与唱片：随底座顶面高度 `deckOffsetY` 平滑升降，旋转中心恒定。
        case platter = 2
        /// 古典大喇叭：随 `w0` 权重向后方支座平滑收拢退隐。
        case antiqueHorn = 3
        /// 复古箱式唱臂：随 `w0 + w1` 呈现。
        case classicArm = 4
        /// 直驱 S 形唱臂与推子：随 `w2` 升起呈现。
        case studioRig = 5
        /// 现代碳纤维直臂：随 `w3` 升起呈现。
        case modernRig = 6
    }

    struct Slice {
        let offset: Int
        let count: Int
    }

    private(set) var vertices = [Vertex]()
    private(set) var indices = [UInt32]()

    private(set) var baseSlice = Slice(offset: 0, count: 0)
    private(set) var hornSlice = Slice(offset: 0, count: 0)
    private(set) var classicArmSlice = Slice(offset: 0, count: 0)
    private(set) var studioRigSlice = Slice(offset: 0, count: 0)
    private(set) var modernRigSlice = Slice(offset: 0, count: 0)

    private var currentRole: PartRole = .fixed
    private var currentHeightScale: Float = 0
    private let tau = Float.pi * 2

    init() {
        var start = indices.count
        buildShadowAndFeet()
        buildCabinet()
        buildSharedPlatter()
        baseSlice = Slice(offset: start, count: indices.count - start)

        start = indices.count
        buildClassicTonearm()
        classicArmSlice = Slice(offset: start, count: indices.count - start)

        start = indices.count
        buildStudioTonearmAndFader()
        studioRigSlice = Slice(offset: start, count: indices.count - start)

        start = indices.count
        buildModernTonearm()
        modernRigSlice = Slice(offset: start, count: indices.count - start)

        start = indices.count
        buildAntiqueHorn()
        hornSlice = Slice(offset: start, count: indices.count - start)
    }

    private mutating func setRole(_ role: PartRole, heightScale: Float = 0) {
        currentRole = role
        currentHeightScale = heightScale
    }

    private mutating func surface(_ material: Surface, _ uCount: Int, _ vCount: Int,
                                  _ sample: (Float, Float) -> Point) {
        let first = vertices.count
        let dx = 1 / Float(uCount)
        let dy = 1 / Float(vCount)
        let roleRaw = Float(currentRole.rawValue)
        let hScale = currentHeightScale
        for j in 0...vCount {
            for i in 0...uCount {
                let u = Float(i) * dx
                let v = Float(j) * dy
                let du = sample(u + 0.001, v) - sample(u - 0.001, v)
                let dv = sample(u, min(1, v + 0.001)) - sample(u, max(0, v - 0.001))
                let cross = simd_cross(du, dv)
                let normal = simd_length_squared(cross) > 1e-20 ? simd_normalize(cross) : Point(0, 1, 0)
                vertices.append(Vertex(
                    position: SIMD4(sample(u, v), Float(material.rawValue)),
                    normal: SIMD4(normal, roleRaw),
                    parameters: [u, v, hScale, 0]
                ))
                if i > 0, j > 0 {
                    let corner = UInt32(first + j * (uCount + 1) + i)
                    let prior = corner - UInt32(uCount + 1)
                    indices.append(contentsOf: [prior - 1, prior, corner, prior - 1, corner, corner - 1])
                }
            }
        }
    }

    private mutating func tube(_ material: Surface, _ start: Point, _ end: Point,
                               _ radius: Float, sides: Int = 24) {
        let diff = end - start
        guard simd_length_squared(diff) > 1e-10 else { return }
        let axis = simd_normalize(diff)
        let reference = abs(axis.y) < 0.95 ? Point(0, 1, 0) : Point(1, 0, 0)
        let a = simd_normalize(simd_cross(axis, reference)) * radius
        let b = simd_cross(axis, a)
        let tau = tau
        surface(material, sides, 1) { u, v in
            start + diff * v + a * cos(tau * u) + b * sin(tau * u)
        }
    }

    private mutating func disk(_ material: Surface, _ center: Point, _ radius: Float, _ height: Float) {
        let segments = radius > 0.3 ? 128 : 32
        let top = center + Point(0, height, 0)
        if height > 0 { tube(material, center, top, radius, sides: segments) }
        let tau = tau
        surface(material, segments, 1) { u, v in
            top + Point(cos(u * tau), 0, sin(u * tau)) * (radius * max(0.001, v))
        }
    }

    private mutating func molding(_ material: Surface, _ y: Float, _ h: Float, _ inset: Float) {
        let x: Float = 1.12 - inset
        let z: Float = 0.90 - inset
        let tau = tau
        func contour(_ u: Float) -> Point {
            let a = u * tau
            let s: Float = abs(sin(a)) < 0.00001 ? 0 : sin(a)
            let c: Float = abs(cos(a)) < 0.00001 ? 0 : cos(a)
            return Point(x * copysign(pow(abs(c), 0.14), c), 0, z * copysign(pow(abs(s), 0.14), s))
        }
        surface(material, 128, 4) { u, v in
            let bevel: Float = 1 - abs(v - 0.5) * abs(v - 0.5) * 0.035
            return contour(u) * bevel + Point(0, y + h * v, 0)
        }
        surface(material, 128, 1) { u, v in
            contour(u) * (0.99125 * max(v, 0.001)) + Point(0, y + h, 0)
        }
    }

    private mutating func buildShadowAndFeet() {
        setRole(.fixed)
        surface(.shadow, 1, 1) { u, v in Point((u - 0.5) * 3.1, -0.006, (v - 0.5) * 2.44) }
        for x: Float in [-0.91, 0.91] {
            for z: Float in [-0.70, 0.70] {
                disk(.ebony, [x, 0, z], 0.085, 0.046)
                disk(.brass, [x, 0.046, z], 0.094, 0.042)
            }
        }
    }

    private mutating func buildCabinet() {
        setRole(.cabinetBody, heightScale: 1)
        molding(.cabinet, 0.09, 0.055, 0)
        molding(.brass, 0.145, 0.014, 0.012)
        molding(.cabinet, 0.159, 0.194, 0.039)
        molding(.brass, 0.353, 0.012, 0.017)
        molding(.cabinet, 0.365, 0.056, 0)
        molding(.ebony, 0.421, 0.012, 0.049)
        molding(.cabinet, 0.433, 0.014, 0.063)
        for x: Float in [-0.94, -0.90, 0.90, 0.94] {
            tube(.brass, [x, 0.16, 0.855], [x, 0.35, 0.855], 0.012)
        }
        surface(.grille, 1, 1) { u, v in [0.66 * (u - 0.5), 0.19 + 0.13 * v, 0.867] }
        for y: Float in [0.19, 0.32] {
            tube(.brass, [-0.34, y, 0.868], [0.34, y, 0.868], 0.009)
        }
    }

    private mutating func buildSharedPlatter() {
        setRole(.platter)
        let x: Float = -0.14
        disk(.platterRim, [x, 0.447, 0.065], 0.822, 0.044)
        disk(.brass, [x, 0.491, 0.065], 0.812, 0.013)
        disk(.ebony, [x, 0.504, 0.065], 0.796, 0.018)
        disk(.record, [x, 0.523, 0.065], 0.791, 0)
        disk(.brass, [x, 0.524, 0.065], 0.048, 0.018)
        disk(.silver, [x, 0.542, 0.065], 0.022, 0.033)
    }

    /// 古典与复古箱式纪元共用的弧形金属唱臂组件。
    private mutating func buildClassicTonearm() {
        setRole(.classicArm)
        disk(.brass, [0.85, 0.45, 0.63], 0.084, 0.04)
        disk(.ebony, [0.85, 0.49, 0.63], 0.069, 0.045)
        disk(.brass, [0.85, 0.535, 0.63], 0.061, 0.006)
        disk(.brass, [0.872, 0.45, -0.29], 0.119, 0.042)
        disk(.ebony, [0.872, 0.49, -0.29], 0.087, 0.174)
        disk(.brass, [0.872, 0.66, -0.29], 0.082, 0.031)
        tube(.silver, [0.872, 0.637, -0.41], [0.754, 0.637, 0.278], 0.027)
        tube(.silver, [0.758, 0.637, 0.265], [0.471, 0.61, 0.498], 0.027)
        tube(.brass, [0.572, 0.617, 0.415], [0.455, 0.607, 0.516], 0.05)
        disk(.ebony, [0.46, 0.538, 0.50], 0.067, 0.079)
        disk(.brass, [0.46, 0.617, 0.50], 0.06, 0.016)
        disk(.silver, [0.46, 0.524, 0.50], 0.008, 0.017)
    }

    /// 经典直驱金属唱盘纪元：万向节金属塔座、配重锤、S 形唱臂与右侧调速推子。
    private mutating func buildStudioTonearmAndFader() {
        setRole(.studioRig)
        let pivot: Point = [0.83, 0.45, -0.34]
        disk(.silver, pivot, 0.155, 0.032)
        disk(.ebony, pivot + [0, 0.032, 0], 0.118, 0.095)
        disk(.silver, pivot + [0, 0.127, 0], 0.094, 0.048)
        tube(.silver, [0.84, 0.60, -0.56], [0.835, 0.60, -0.42], 0.058)
        tube(.silver, [0.835, 0.60, -0.42], [0.87, 0.595, -0.05], 0.020)
        tube(.silver, [0.87, 0.595, -0.05], [0.69, 0.585, 0.28], 0.020)
        tube(.silver, [0.69, 0.585, 0.28], [0.465, 0.568, 0.495], 0.019)
        tube(.ebony, [0.515, 0.574, 0.45], [0.44, 0.558, 0.52], 0.034)
        disk(.silver, [0.45, 0.524, 0.505], 0.008, 0.022)
        surface(.ebony, 1, 1) { u, v in [0.92 + (u - 0.5) * 0.11, 0.452, 0.18 + v * 0.52] }
        disk(.silver, [0.92, 0.453, 0.44], 0.052, 0.042)
        disk(.silver, [-0.95, 0.450, 0.68], 0.072, 0.026)
    }

    /// 现代透明亚克力悬浮纪元：极简碳纤维直臂、圆柱单点轴承与中轴唱片镇。
    private mutating func buildModernTonearm() {
        setRole(.modernRig)
        let pivot: Point = [0.82, 0.45, -0.36]
        disk(.silver, pivot, 0.112, 0.045)
        disk(.carbon, pivot + [0, 0.045, 0], 0.068, 0.115)
        tube(.brass, [0.855, 0.585, -0.53], [0.84, 0.585, -0.43], 0.050)
        tube(.carbon, [0.84, 0.585, -0.43], [0.455, 0.558, 0.505], 0.017)
        tube(.brass, [0.495, 0.562, 0.46], [0.442, 0.548, 0.522], 0.028)
        disk(.silver, [0.45, 0.523, 0.508], 0.007, 0.019)
        disk(.silver, [-0.14, 0.524, 0.065], 0.095, 0.062)
        disk(.brass, [-0.14, 0.586, 0.065], 0.082, 0.012)
    }

    private mutating func buildAntiqueHorn() {
        setRole(.antiqueHorn)
        let tau = tau
        let mouth = Point(-0.20, 2.02, -0.10)
        let axis = simd_normalize(Point(-0.46, 0.20, 0.89))
        let right = simd_normalize(simd_cross(Point(0, 1, 0), axis))
        let up = simd_cross(axis, right)
        let root = mouth - axis * 1.12
        let stand = Point(0.807, 0.445, -0.623)
        disk(.brass, stand, 0.148, 0.056)
        disk(.ebony, stand + Point(0, 0.056, 0), 0.123, 0.126)
        disk(.brass, stand + Point(0, 0.18, 0), 0.102, 0.05)
        func pipe(_ t: Float) -> Point {
            let s = 1 - t
            let a = stand + Point(0, 0.19, 0)
            let b = stand + Point(0.22, 1.43, 0)
            let c = root - axis * 0.63
            return a * (s * s * s) + b * (3 * s * s * t) + c * (3 * s * t * t) + root * (t * t * t)
        }
        surface(.brass, 36, 60) { u, t in
            let direction = simd_normalize(pipe(t + 0.002) - pipe(t - 0.002))
            let a = simd_normalize(simd_cross(Point(0, 0, 1), direction))
            let b = simd_cross(direction, a)
            return pipe(t) + (a * cos(tau * u) + b * sin(tau * u)) * 0.085
        }
        for i: Float in [0.13, 0.16, 0.79, 0.83] {
            tube(.brass, pipe(i), pipe(i + 0.017), 0.10)
        }

        func flare(_ u: Float, _ v: Float) -> Point {
            let a = u * tau
            let petal = cos(a * 12)
            let radius: Float = 0.086 + 0.12 * v + (0.733 + 0.033 * petal) * v * v * v
            let length: Float = 1.12 * v - 0.032 * petal * v * v
            let rim = right * cos(a) + up * sin(a)
            return root + axis * length + rim * radius
        }
        surface(.bell, 216, 48, flare)
        surface(.ebony, 48, 1) { u, v in
            root + (right * cos(tau * u) + up * sin(tau * u)) * (0.087 * max(0.001, v))
        }
        surface(.brass, 216, 12) { u, v in
            let rim = right * cos(tau * u) + up * sin(tau * u)
            return flare(u, 1) + (axis * cos(v * tau) + rim * sin(v * tau)) * 0.022
        }
        for i in 0..<12 {
            let angle = (Float(i) + 0.5) / 12
            surface(.brass, 8, 26) { u, t in
                let v = 0.46 + 0.54 * t
                let a = tau * angle
                let tangent = up * cos(a) - right * sin(a)
                let radial = right * cos(a) + up * sin(a)
                let trim = tangent * cos(tau * u) + (axis - radial * 0.6) * sin(tau * u)
                return flare(angle, v) + trim * (0.0075 * v)
            }
        }
    }
}
#endif
