import Testing
@testable import PrimuseKit

@Suite("播放页传输键一行")
struct NowPlayingTransportRowPolicyTests {
    private typealias Policy = NowPlayingTransportRowPolicy

    /// 实心圆符号画出来比字号宽约 17%，不足 56 的按 56 的点按范围算。
    private func playWidth(_ sizes: Policy.Sizes) -> Double {
        max(56, sizes.playDiameter * 1.17)
    }

    /// 上一首、下一首的中心离播放键多远。
    private func skipOffsets(_ centers: [Double], width: Double) throws -> (previous: Double, next: Double) {
        let middle = centers.firstIndex(where: { abs($0 - width / 2) < 0.001 })
        let play = try #require(middle)
        try #require(play > 0)
        try #require(play + 1 < centers.count)
        return (centers[play] - centers[play - 1], centers[play + 1] - centers[play])
    }

    // MARK: 大小

    @Test("普通 iPhone 与 iPad 不论多高都是原来的大小")
    func ordinaryDevicesKeepTheirSizes() {
        for height in [320.0, 393, 667, 812, 852, 956, 1180, 1366] {
            #expect(Policy.sizes(isFoldable: false, height: height) == Policy.standard)
        }
        #expect(Policy.standard == .init(playDiameter: 56, scale: 1))
        #expect(Policy.wideColumn == .init(playDiameter: 60, scale: 1))
    }

    @Test("iPhone Duo：外屏两个方向、内屏横握、挤着封面条的半折下半屏收到 48，内屏竖握与整块半折是 56")
    func foldableSizes() {
        for height in [678.0, 466, 669, 626, 475.5, 445] {
            #expect(Policy.sizes(isFoldable: true, height: height) == Policy.foldableShort)
        }
        for height in [951.0, 890, .infinity] {
            #expect(Policy.sizes(isFoldable: true, height: height) == Policy.standard)
        }
    }

    @Test("收小时三颗键一起收，彼此的比例和普通 iPhone 一样")
    func foldableKeepsProportions() {
        let phone = Policy.standard.playDiameter / Policy.standard.scale
        let duo = Policy.foldableShort.playDiameter / Policy.foldableShort.scale
        #expect(abs(phone - duo) < 0.001)
        // 有声书 64 / 72、电台与全屏歌词 68：跟着收，仍大于 44 的点按下限。
        #expect(Policy.foldableShort.scaled(64) == 55)
        #expect(Policy.foldableShort.scaled(72) == 62)
        #expect(Policy.foldableShort.scaled(68) == 58)
        #expect(Policy.standard.scaled(68) == 68)
    }

    // MARK: 位置

    @Test("两侧都空时三颗键落在 23%、50%、77%", arguments: [375.0, 393, 402, 440])
    func threeKeysUseTheFreedWidth(width: Double) {
        let centers = Policy.centers(width: width, play: playWidth(.init(playDiameter: 56, scale: 1)))
        #expect(centers.count == 3)
        #expect(abs(centers[0] / width - 0.23) < 0.001)
        #expect(abs(centers[1] / width - 0.5) < 0.001)
        #expect(abs(centers[2] / width - 0.77) < 0.001)
    }

    @Test("两侧都有键时和原来一样平均排开", arguments: [(375.0, 79.0), (393.0, 82.0), (402.0, 83.5), (440.0, 89.8)])
    func bothSidesKeepTheOriginalPositions(width: Double, offset: Double) throws {
        let centers = Policy.centers(width: width, play: 65.5, leading: [44], trailing: [44])
        #expect(centers.count == 5)
        let offsets = try skipOffsets(centers, width: width)
        #expect(abs(offsets.previous - offset) < 0.5)
        #expect(abs(offsets.next - offset) < 0.5)
        // 每半边三道间隙一样宽：播放键旁、两颗键之间、最外面。
        let inner = (centers[3] - 28) - (centers[2] + 65.5 / 2)
        let middle = (centers[4] - 22) - (centers[3] + 28)
        let outer = width - (centers[4] + 22)
        #expect(abs(inner - middle) < 0.001)
        #expect(abs(middle - outer) < 0.001)
    }

    @Test("只空一侧时留下的键不动，上一首、下一首和两侧都有键时同一处，左右仍然对称")
    func oneSideStaysSymmetrical() {
        for width in stride(from: 344.0, through: 1024, by: 20) {
            let both = Policy.centers(width: width, play: 65.5, leading: [44], trailing: [44])
            let leadingOnly = Policy.centers(width: width, play: 65.5, leading: [44])
            let trailingOnly = Policy.centers(width: width, play: 65.5, trailing: [44])
            #expect(leadingOnly == Array(both.prefix(4)))
            #expect(trailingOnly == Array(both.suffix(4)))
        }
    }

    @Test("藏掉两侧时上一首、下一首只往外走，不会挤到播放键，也不出这一行")
    func hidingSidesNeverMovesKeysInwards() throws {
        for width in stride(from: 200.0, through: 1400, by: 1) {
            for play in [56.0, 65.5, 70.2] {
                let three = try skipOffsets(Policy.centers(width: width, play: play), width: width)
                let five = try skipOffsets(
                    Policy.centers(width: width, play: play, leading: [44], trailing: [44]), width: width
                )
                #expect(three.previous >= five.previous - 0.001)
                #expect(abs(three.previous - three.next) < 0.001)
                #expect(three.previous >= (play + 56) / 2 - 0.001)
                #expect(three.next + 28 <= width / 2 + 0.001)
                // 放得下两侧的宽度上,藏掉以后至少挪开这么多才看得出来。
                if width >= 344 { #expect(three.next - five.next >= 15) }
            }
        }
    }

    @Test("宽窗口上不散开：Duo 内屏与 iPad 横屏左栏停在 144，iPad 竖屏只比两侧有键时再往外一点")
    func wideWindowsStayTogether() throws {
        for width in [626.0, 669] {
            let offsets = try skipOffsets(Policy.centers(width: width, play: 65.5), width: width)
            #expect(abs(offsets.next - 144) < 0.001)
        }
        for width in [566.5, 590, 597] {
            let offsets = try skipOffsets(Policy.centers(width: width, play: 70.2), width: width)
            #expect(abs(offsets.next - 144) < 0.001)
        }
        for width in [820.0, 1024] {
            let three = try skipOffsets(Policy.centers(width: width, play: 65.5), width: width)
            let five = try skipOffsets(
                Policy.centers(width: width, play: 65.5, leading: [44], trailing: [44]), width: width
            )
            #expect(three.next - five.next > 15)
            #expect(three.next - five.next < 30)
            #expect(three.next < width * 0.23)
        }
    }

    @Test("手机横屏右栏放不下两侧时三颗键平均排开，和原来一样", arguments: [281.0, 300, 343])
    func narrowColumnSpreadsEvenly(width: Double) throws {
        let play = 65.5
        let offsets = try skipOffsets(Policy.centers(width: width, play: play, fitsSides: false), width: width)
        #expect(abs(offsets.next - (width + play) / 4) < 0.001)
        #expect(abs(offsets.previous - offsets.next) < 0.001)
    }

    @Test("播客最多七颗键：375 宽的手机上不重叠，320 宽时均摊挤一点，最外面的键仍完整留在屏幕里", arguments: [(375.0, 0.0), (320.0, -6.0)])
    func sevenKeysFitTheNarrowestPhone(width: Double, minimumSpace: Double) {
        let widths = [44.0, 44, 56, 65.5, 56, 44, 44]
        let centers = Policy.centers(width: width, play: 65.5, leading: [44, 44], trailing: [44, 44])
        #expect(centers.count == widths.count)
        #expect(centers[0] - 22 >= -0.001)
        #expect(centers[6] + 22 <= width + 0.001)
        for index in 1..<widths.count {
            let space = (centers[index] - centers[index - 1]) - (widths[index] + widths[index - 1]) / 2
            #expect(space >= minimumSpace)
        }
    }

    @Test("320 宽的手机上五颗键不重叠")
    func fiveKeysFitASmallPhone() {
        let widths = [44.0, 56, 65.5, 56, 44]
        let centers = Policy.centers(width: 320, play: 65.5, leading: [44], trailing: [44])
        #expect(centers.count == widths.count)
        #expect(centers[0] - 22 >= 8)
        for index in 1..<widths.count {
            let space = (centers[index] - centers[index - 1]) - (widths[index] + widths[index - 1]) / 2
            #expect(space >= 8)
        }
    }

    @Test("宽度是零或比三颗键还窄时照样给得出位置")
    func degenerateWidths() {
        #expect(Policy.centers(width: 0, play: 56).count == 3)
        #expect(Policy.centers(width: 120, play: 56, leading: [44], trailing: [44]).count == 5)
    }

    @Test("全屏歌词底下那一排：三颗键收在正中，两侧的键贴着两头，只摆一侧时三颗键不动")
    func dockStaysCompact() {
        let both = Policy.dockCenters(width: 353, play: 68, skip: 64, spacing: 10, leading: [44], trailing: [44])
        #expect(both == [22, 100.5, 176.5, 252.5, 331])
        let one = Policy.dockCenters(width: 353, play: 68, skip: 64, spacing: 10, leading: [44])
        #expect(one == [22, 100.5, 176.5, 252.5])
        let none = Policy.dockCenters(width: 353, play: 68, skip: 64, spacing: 10)
        #expect(none == [100.5, 176.5, 252.5])
        // 320 宽的手机上间距先让,上一首、下一首最多只压着两侧的键 2 点。
        let narrow = Policy.dockCenters(width: 280, play: 68, skip: 64, spacing: 10, leading: [44], trailing: [44])
        #expect(narrow == [22, 74, 140, 206, 258])
    }

    @Test("手机上两端都空着时进出全屏歌词三颗键在同一处")
    func dockMatchesThePage() {
        // 播放页 56 的圆、56 的格子，全屏歌词 68 的圆、64 的格子。
        for width in [375.0, 393, 402, 440] {
            #expect(Policy.centers(width: width, play: 65.5) == Policy.centers(width: width, play: 68, skip: 64))
        }
    }
}
