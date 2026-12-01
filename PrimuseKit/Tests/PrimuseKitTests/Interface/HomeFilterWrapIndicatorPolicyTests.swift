import Testing
@testable import PrimuseKit

@Suite("Home filter wrap indicator policy")
struct HomeFilterWrapIndicatorPolicyTests {
    @Test("首项与末项互切走穿屏最短步长，普通相邻切换保持单胶囊线性位移")
    func stepDeltaAndWrapDetection() {
        #expect(HomeFilterWrapIndicatorPolicy.isWrapTransition(from: 0, to: 4, count: 5))
        #expect(HomeFilterWrapIndicatorPolicy.isWrapTransition(from: 4, to: 0, count: 5))
        #expect(!HomeFilterWrapIndicatorPolicy.isWrapTransition(from: 0, to: 1, count: 5))
        #expect(!HomeFilterWrapIndicatorPolicy.isWrapTransition(from: 1, to: 3, count: 5))
        #expect(!HomeFilterWrapIndicatorPolicy.isWrapTransition(from: 0, to: 1, count: 2))

        #expect(HomeFilterWrapIndicatorPolicy.stepDelta(from: 0, to: 4, count: 5) == -1)
        #expect(HomeFilterWrapIndicatorPolicy.stepDelta(from: 4, to: 0, count: 5) == 1)
        #expect(HomeFilterWrapIndicatorPolicy.stepDelta(from: 1, to: 2, count: 5) == 1)
        #expect(HomeFilterWrapIndicatorPolicy.stepDelta(from: 3, to: 1, count: 5) == -2)
        #expect(HomeFilterWrapIndicatorPolicy.stepDelta(from: 0, to: 1, count: 2) == 1)
    }

    @Test("首项向末项跨界滑动及落位期间同时给出左出右入双胶囊坐标")
    func firstToLastWrapProducesDualEdgeCapsules() {
        let initial = HomeFilterWrapIndicatorPolicy.resolve(
            previousIndex: nil,
            previousAnchor: 0,
            previousWrapping: false,
            selectedIndex: 0,
            targetIndex: nil,
            progress: 0,
            count: 5
        )
        #expect(initial == .init(anchor: 0, phase: 0, isWrapping: false))
        #expect(HomeFilterWrapIndicatorPolicy.visibleIndices(
            phase: initial.phase, anchor: initial.anchor, count: 5, isWrapping: initial.isWrapping
        ) == [0])

        let dragging = HomeFilterWrapIndicatorPolicy.resolve(
            previousIndex: 0,
            previousAnchor: initial.anchor,
            previousWrapping: initial.isWrapping,
            selectedIndex: 0,
            targetIndex: 4,
            progress: 0.35,
            count: 5
        )
        #expect(dragging.anchor == 0)
        #expect(abs(dragging.phase - (-0.35)) < 1e-9)
        #expect(dragging.isWrapping)

        let dragIndices = HomeFilterWrapIndicatorPolicy.visibleIndices(
            phase: dragging.phase, anchor: dragging.anchor, count: 5, isWrapping: dragging.isWrapping
        )
        #expect(dragIndices.count == 2)
        #expect(abs(dragIndices[0] - (-0.35)) < 1e-9)
        #expect(abs(dragIndices[1] - 4.65) < 1e-9)

        let committed = HomeFilterWrapIndicatorPolicy.resolve(
            previousIndex: 0,
            previousAnchor: dragging.anchor,
            previousWrapping: dragging.isWrapping,
            selectedIndex: 4,
            targetIndex: nil,
            progress: 0,
            count: 5
        )
        #expect(committed == .init(anchor: -1, phase: -1, isWrapping: true))
        #expect(HomeFilterWrapIndicatorPolicy.visibleIndices(
            phase: committed.phase, anchor: committed.anchor, count: 5, isWrapping: committed.isWrapping
        ) == [4])
    }

    @Test("末项向首项跨界切换在展开坐标上连续衔接，并正确映射 LTR 与 RTL 中心坐标")
    func lastToFirstWrapAndPhysicalCenterX() {
        let atLast = HomeFilterWrapIndicatorPolicy.State(anchor: -1, phase: -1, isWrapping: true)
        let draggingForward = HomeFilterWrapIndicatorPolicy.resolve(
            previousIndex: 4,
            previousAnchor: atLast.anchor,
            previousWrapping: atLast.isWrapping,
            selectedIndex: 4,
            targetIndex: 0,
            progress: 0.4,
            count: 5
        )
        #expect(abs(draggingForward.phase - (-0.6)) < 1e-9)
        #expect(draggingForward.isWrapping)

        let indices = HomeFilterWrapIndicatorPolicy.visibleIndices(
            phase: draggingForward.phase, anchor: draggingForward.anchor, count: 5, isWrapping: true
        )
        #expect(indices.count == 2)
        #expect(abs(indices[0] - (-0.6)) < 1e-9)
        #expect(abs(indices[1] - 4.4) < 1e-9)

        // 5 格总宽 500 时每格 100pt：左侧滑入胶囊中心在 -10pt，右侧滑出胶囊中心在 490pt。
        #expect(abs(HomeFilterWrapIndicatorPolicy.centerX(index: indices[0], count: 5, totalWidth: 500) - (-10)) < 1e-9)
        #expect(abs(HomeFilterWrapIndicatorPolicy.centerX(index: indices[1], count: 5, totalWidth: 500) - 490) < 1e-9)
        #expect(abs(HomeFilterWrapIndicatorPolicy.centerX(index: indices[0], count: 5, totalWidth: 500, isRightToLeft: true) - 510) < 1e-9)

        // 随后切到相邻第 1 项时退回普通单胶囊路径，即使弹簧轻微过冲也不会在对侧边缘露头。
        let ordinary = HomeFilterWrapIndicatorPolicy.resolve(
            previousIndex: 0,
            previousAnchor: 0,
            previousWrapping: true,
            selectedIndex: 1,
            targetIndex: nil,
            progress: 0,
            count: 5
        )
        #expect(!ordinary.isWrapping)
        let backToZero = HomeFilterWrapIndicatorPolicy.resolve(
            previousIndex: 1,
            previousAnchor: ordinary.anchor,
            previousWrapping: ordinary.isWrapping,
            selectedIndex: 0,
            targetIndex: nil,
            progress: 0,
            count: 5
        )
        #expect(!backToZero.isWrapping)
        let overshoot = HomeFilterWrapIndicatorPolicy.visibleIndices(
            phase: -0.02, anchor: backToZero.anchor, count: 5, isWrapping: backToZero.isWrapping
        )
        #expect(overshoot == [-0.02])
    }
}
