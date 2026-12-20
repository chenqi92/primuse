import CoreGraphics
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// iPhone Duo 桌面半折的铰链动效:姿态的投影变换、动效状态和折叠姿态。
@MainActor
final class NowPlayingFoldMotionTests: XCTestCase {
    /// 平面上的点经投影变换以后落在哪儿。
    private func project(_ point: CGPoint, _ transform: ProjectionTransform) -> CGPoint {
        let x = point.x * transform.m11 + point.y * transform.m21 + transform.m31
        let y = point.x * transform.m12 + point.y * transform.m22 + transform.m32
        let w = point.x * transform.m13 + point.y * transform.m23 + transform.m33
        return CGPoint(x: x / w, y: y / w)
    }

    private func effect(_ role: NowPlayingFoldPose.Role, amount: Double = 0.5, axis: CGPoint? = nil) -> NowPlayingFoldPoseEffect {
        NowPlayingFoldPoseEffect(amount: amount, energy: 1, axis: axis ?? .zero, usesOwnBottom: axis == nil, role: role)
    }

    /// 折到一半:封面以底边为轴往后仰(上沿离人远,透视下比底边窄、往下落),整块往折痕沉。
    func testCoverLeansBackAboutItsBottomEdgeAndSinks() {
        let pose = TabletopFoldMotionPolicy.pose(amount: 0.5, energy: 1)
        let transform = effect(.near).effectValue(size: CGSize(width: 200, height: 200))
        let topLeft = project(.zero, transform)
        let topRight = project(CGPoint(x: 200, y: 0), transform)
        let bottomLeft = project(CGPoint(x: 0, y: 200), transform)
        let bottomRight = project(CGPoint(x: 200, y: 200), transform)
        XCTAssertLessThan(topRight.x - topLeft.x, bottomRight.x - bottomLeft.x)
        XCTAssertEqual(bottomLeft.y, 200 + pose.sink, accuracy: 0.01)
        XCTAssertGreaterThan(topLeft.y, pose.sink)
        XCTAssertLessThan(topLeft.y, bottomLeft.y)
        // 左右对称。
        XCTAssertEqual(topLeft.x + topRight.x, 200, accuracy: 0.01)
    }

    /// 摊平、到了桌面、停手以后都不变形。
    func testRestingPosesAreIdentity() {
        let point = CGPoint(x: 37, y: 91)
        for amount in [0.0, 1.0] {
            let resting = project(point, effect(.near, amount: amount).effectValue(size: CGSize(width: 200, height: 200)))
            XCTAssertEqual(resting.x, point.x, accuracy: 0.000_1)
            XCTAssertEqual(resting.y, point.y, accuracy: 0.000_1)
        }
        let settled = NowPlayingFoldPoseEffect(amount: 0.5, energy: 0, axis: .zero, usesOwnBottom: true, role: .near)
        XCTAssertEqual(project(point, settled.effectValue(size: CGSize(width: 200, height: 200))).y, point.y, accuracy: 0.000_1)
    }

    /// 歌词那一栏只沉一半,不仰、不缩;整页大小的封面层按给的轴(封面底边)仰。
    func testLyricsOnlySinkAndTheCoverLayerUsesTheGivenAxis() {
        let pose = TabletopFoldMotionPolicy.pose(amount: 0.5, energy: 1)
        let lyrics = project(CGPoint(x: 10, y: 20), effect(.lyrics).effectValue(size: CGSize(width: 300, height: 400)))
        XCTAssertEqual(lyrics.x, 10, accuracy: 0.000_1)
        XCTAssertEqual(lyrics.y, 20 + pose.lyricsSink, accuracy: 0.000_1)
        let axis = CGPoint(x: 150, y: 300)
        let pivot = project(axis, effect(.near, axis: axis).effectValue(size: CGSize(width: 400, height: 800)))
        XCTAssertEqual(pivot.x, 150, accuracy: 0.001)
        XCTAssertEqual(pivot.y, 300 + pose.sink, accuracy: 0.001)
    }

    /// 动效关着时只学标定、不动;开着时读数推动折叠量,手一动活跃度到 1;合上、关掉时立刻回到原样。
    func testMotionMovesOnlyWhileEnabledAndResets() {
        let motion = NowPlayingFoldMotion()
        motion.receive(status: .partiallyOpen, angle: 140, at: 1)
        XCTAssertEqual(motion.amount, 0)
        XCTAssertEqual(motion.energy, 0)
        motion.setEnabled(true)
        motion.receive(status: .fullyOpen, angle: 180, at: 2)
        motion.receive(status: .partiallyOpen, angle: 140, at: 2.1)
        XCTAssertGreaterThan(motion.amount, 0)
        XCTAssertLessThan(motion.amount, 1)
        XCTAssertEqual(motion.energy, 1)
        motion.receive(status: .closed, angle: 0, at: 3)
        XCTAssertEqual(motion.amount, 0)
        XCTAssertEqual(motion.energy, 0)
        motion.receive(status: .partiallyOpen, angle: 110, at: 4)
        XCTAssertGreaterThan(motion.amount, 0.9)
        motion.setEnabled(false)
        XCTAssertEqual(motion.amount, 0)
        XCTAssertEqual(motion.energy, 0)
    }

    func testOnlySplittableLayoutsObserveFoldGeometry() {
        var reads = 0
        func verticalFold() -> Bool {
            reads += 1
            return true
        }
        XCTAssertEqual(NowPlayingFoldPosture(arrangement: nil, hasVerticalFold: verticalFold()), .flat)
        XCTAssertEqual(NowPlayingFoldPosture(arrangement: .split(canSplit: false), hasVerticalFold: verticalFold()), .flat)
        let table = NowPlayingArrangement.tabletop(foldMinY: 460, foldMaxY: 480)
        XCTAssertEqual(NowPlayingFoldPosture(arrangement: table, hasVerticalFold: verticalFold()), .tabletop)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(NowPlayingFoldPosture(arrangement: .split(canSplit: true), hasVerticalFold: verticalFold()), .book)
        XCTAssertEqual(reads, 1)
    }

    /// 折叠姿态由排法和折痕方向看出来;换构图的键不带折痕坐标。
    func testFoldPostureAndArrangementKind() {
        XCTAssertEqual(NowPlayingFoldPosture(arrangement: nil, hasVerticalFold: false), .flat)
        XCTAssertEqual(NowPlayingFoldPosture(arrangement: .tabletop(foldMinY: 460, foldMaxY: 480), hasVerticalFold: false), .tabletop)
        XCTAssertEqual(NowPlayingFoldPosture(arrangement: .split(canSplit: true), hasVerticalFold: true), .book)
        XCTAssertEqual(NowPlayingFoldPosture(arrangement: .split(canSplit: true), hasVerticalFold: false), .flat)
        XCTAssertEqual(NowPlayingFoldPosture(arrangement: .split(canSplit: false), hasVerticalFold: true), .flat)
        XCTAssertEqual(
            NowPlayingArrangement.tabletop(foldMinY: 460, foldMaxY: 480).kind,
            NowPlayingArrangement.tabletop(foldMinY: 455, foldMaxY: 485).kind
        )
        XCTAssertNotEqual(NowPlayingArrangement.split(canSplit: true).kind, NowPlayingArrangement.split(canSplit: false).kind)
    }
}
