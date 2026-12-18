import Testing
@testable import PrimuseKit

struct GramophoneProjectionTests {
    func project(_ point: SIMD3<Float>, camera: GramophoneProjection, table: Bool) -> SIMD2<Float> {
        let rows = camera.rows(table: table)
        func dot(_ row: SIMD4<Float>) -> Float {
            row.x * point.x + row.y * point.y + row.z * point.z + row.w
        }
        return SIMD2(dot(rows.x), dot(rows.y)) / dot(rows.w)
    }

    @Test(arguments: [70, 90, 105, 135])
    func hingeContinuity(angle: Int) {
        for x: Float in [-1, 0, 1] {
            let camera = GramophoneProjection(viewpoint: [x, 0.6], degrees: Float(angle))
            let hinge: SIMD3<Float> = [0.67, 0, 0]
            let point = hinge + (camera.eye - hinge) * 0.28
            for table in [true, false] {
                let hit = project(point, camera: camera, table: table)
                #expect(abs(hit.x - hinge.x) < 0.0001)
                #expect(abs(hit.y) < 0.0001)
            }
        }
    }

    @Test func parallaxChangesWithDepth() {
        let head = GramophoneProjection(viewpoint: [0.8, 0], degrees: 90)
        #expect(project([0, 1, -1], camera: head, table: false).x > 0)
        #expect(project([0, 1, 1], camera: head, table: false).x < 0)
        #expect(project([0, 0, 1], camera: head, table: true).y == -1)
    }

    @Test func tabletopEntryAndExit() {
        var showing = false
        for (degrees, expected) in [(180, false), (150, false), (127.8, true), (135, true), (141, false),
                                    (135, false), (90, true), (68, true), (60, false), (0, false)] {
            showing = GramophoneProjection.isTabletop(degrees: Double(degrees), wasTabletop: showing)
            #expect(showing == expected)
        }
        #expect(!GramophoneProjection.isTabletop(degrees: .nan, wasTabletop: true))
    }

    @Test func recordSpeed() {
        #expect(abs(GramophoneProjection.rotation(playingSeconds: 0.9) - .pi) < 0.0001)
        #expect(abs(GramophoneProjection.rotation(playingSeconds: 2.25) - .pi / 2) < 0.0001)
    }

    @Test func engravingCatchesLightFromTheRight() {
        let front = GramophoneProjection(viewpoint: .zero, degrees: 90).engravingLight(playingSeconds: nil)
        let left = GramophoneProjection(viewpoint: [-1, 0], degrees: 90).engravingLight(playingSeconds: nil)
        let right = GramophoneProjection(viewpoint: [1, 0], degrees: 90).engravingLight(playingSeconds: nil)
        #expect(front.reflection < 0.1 && left.reflection <= front.reflection)
        #expect(right.reflection > 5 * front.reflection)
        #expect(right.sweep < 0)
    }

    @Test func engravingGlintIsBriefAndRepeatsDuringPlayback() {
        let camera = GramophoneProjection(viewpoint: .zero, degrees: 127.8)
        func sweep(_ seconds: Double?) -> Float { camera.engravingLight(playingSeconds: seconds).sweep }
        #expect(sweep(0) < 0 && sweep(5) < 0 && sweep(7) > 1)
        #expect(sweep(5.8) < sweep(6) && sweep(6) < sweep(6.2))
        #expect(abs(sweep(6) - 0.5) < 0.001 && sweep(6) == sweep(18))
        #expect(sweep(nil) < 0 && sweep(.infinity) < 0)
    }
}
