#if os(iOS)
import simd
import Foundation

/// 静态几何只生成一次。顶点的第四分量是材质号，参数保存局部纹理坐标。
nonisolated struct GramophoneGeometry {
    typealias Point = SIMD3<Float>
    struct Vertex {
        var position, normal, parameters: SIMD4<Float>
    }

    enum Surface: Int {
        case walnut, brass, ebony, bell, record, silver, grille, shadow
    }

    private(set) var vertices = [Vertex]()
    private(set) var indices = [UInt32]()
    private let tau = Float.pi * 2

    init() {
        cabinet()
        turntable()
        horn()
    }

    private mutating func surface(_ material: Surface, _ uCount: Int, _ vCount: Int,
                                  _ sample: (Float, Float) -> Point) {
        let first = vertices.count
        let dx = 1 / Float(uCount)
        let dy = 1 / Float(vCount)
        for j in 0...vCount {
            for i in 0...uCount {
                let u = Float(i) * dx
                let v = Float(j) * dy
                let du = sample(u + 0.001, v) - sample(u - 0.001, v)
                let dv = sample(u, min(1, v + 0.001)) - sample(u, max(0, v - 0.001))
                let cross = simd_cross(du, dv)
                let normal = simd_length_squared(cross) > 1e-20 ? simd_normalize(cross) : Point(0, 1, 0)
                vertices.append(Vertex(position: SIMD4(sample(u, v), Float(material.rawValue)),
                                       normal: SIMD4(normal, 0), parameters: [u, v, 0, 0]))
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
        let axis = simd_normalize(end - start)
        let reference = abs(axis.y) < 0.95 ? Point(0, 1, 0) : Point(1, 0, 0)
        let a = simd_normalize(simd_cross(axis, reference)) * radius
        let b = simd_cross(axis, a)
        let tau = tau
        surface(material, sides, 1) { u, v in
            start + (end - start) * v + a * cos(tau * u) + b * sin(tau * u)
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

    private mutating func cabinet() {
        surface(.shadow, 1, 1) { u, v in Point((u - 0.5) * 3.1, -0.006, (v - 0.5) * 2.44) }
        for x: Float in [-0.91, 0.91] {
            for z: Float in [-0.70, 0.70] {
                disk(.ebony, [x, 0, z], 0.085, 0.052)
                disk(.brass, [x, 0.05, z], 0.095, 0.044)
            }
        }
        molding(.walnut, 0.09, 0.055, 0)
        molding(.brass, 0.145, 0.014, 0.012)
        molding(.walnut, 0.159, 0.194, 0.039)
        molding(.brass, 0.353, 0.012, 0.017)
        molding(.walnut, 0.365, 0.056, 0)
        molding(.ebony, 0.421, 0.012, 0.049)
        molding(.walnut, 0.433, 0.014, 0.063)
        for x: Float in [-0.94, -0.90, 0.90, 0.94] {
            tube(.brass, [x, 0.16, 0.855], [x, 0.35, 0.855], 0.012)
        }
        surface(.grille, 1, 1) { u, v in [0.66 * (u - 0.5), 0.19 + 0.13 * v, 0.867] }
        for y: Float in [0.19, 0.32] {
            tube(.brass, [-0.34, y, 0.868], [0.34, y, 0.868], 0.009)
        }
    }

    private mutating func turntable() {
        let x: Float = -0.14
        disk(.ebony, [x, 0.447, 0.065], 0.817, 0.042)
        disk(.brass, [x, 0.489, 0.065], 0.811, 0.015)
        disk(.ebony, [x, 0.504, 0.065], 0.796, 0.018)
        disk(.record, [x, 0.523, 0.065], 0.791, 0)
        disk(.brass, [x, 0.524, 0.065], 0.048, 0.018)
        disk(.silver, [x, 0.542, 0.065], 0.022, 0.031)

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

    private mutating func horn() {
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
            return a * (s*s*s) + b * (3*s*s*t) + c * (3*s*t*t) + root * (t*t*t)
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
