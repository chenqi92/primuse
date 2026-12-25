import Foundation
import Testing
@testable import PrimuseKit

/// iPhone Duo 开着首页开合时停在哪。
@Suite("开合后停在原来那一块")
struct HomeFoldPlacePolicyTests {
    private typealias Policy = HomeFoldPlacePolicy
    private typealias Slot = HomeFoldPlacePolicy.Slot

    /// 外屏：一栏往下叠。
    private let outer = [
        Slot(id: "resume", minX: 0, minY: 500, height: 200),
        Slot(id: "albums", minX: 0, minY: 724, height: 900),
        Slot(id: "songs", minX: 0, minY: 1648, height: 300),
        Slot(id: "artists", minX: 0, minY: 1972, height: 160),
    ]
    /// 内屏：同样几块，封面网格多排几列，两块并排。
    private let inner = [
        Slot(id: "resume", minX: 0, minY: 420, height: 200),
        Slot(id: "albums", minX: 0, minY: 644, height: 420),
        Slot(id: "songs", minX: 0, minY: 1088, height: 300),
        Slot(id: "artists", minX: 433, minY: 1088, height: 160),
    ]

    @Test("看到专辑网格中间时展开，停在专辑那一块的顶上，不会滚到后面几块去")
    func unfoldingInTheMiddleOfTheAlbums() throws {
        let place = try #require(Policy.place(scrollY: 1000, slots: outer))
        #expect(place.id == "albums")
        // 展开后这一块一屏放得下，从它的顶边看起。照点数留在 1000 的话，看到的已经是下一块了。
        #expect(Policy.scrollY(for: place, slots: inner, viewportHeight: 620) == 644)
        #expect(Policy.place(scrollY: 1000, slots: inner)?.id == "songs")
    }

    @Test("合上后一屏放不下的那一块，停在原来看到的那一处")
    func foldingBackIntoATallSection() throws {
        // 专辑那一块从 644 起、420 高，上沿停在四分之一处。
        let place = try #require(Policy.place(scrollY: 749, slots: inner))
        #expect(place.id == "albums")
        #expect(abs(place.fraction - 0.25) < 0.0001)
        // 外屏上这一块从 724 起、900 高，视口 620：回到四分之一处，724 + 225。
        #expect(Policy.scrollY(for: place, slots: outer, viewportHeight: 620) == 949)
        // 停在很靠下的地方时，也留半屏它自己的内容（1624 − 310），不会只露出一条边。
        let low = Policy.Place(id: "albums", offset: 399, height: 420)
        #expect(Policy.scrollY(for: low, slots: outer, viewportHeight: 620) == 1314)
    }

    @Test("展开后露在最上面的还是原来那一块")
    func unfoldingKeepsTheSection() throws {
        for y in stride(from: 520.0, through: 2100, by: 20) {
            let place = try #require(Policy.place(scrollY: y, slots: outer))
            let opened = try #require(Policy.scrollY(for: place, slots: inner, viewportHeight: 620))
            let again = try #require(Policy.place(scrollY: opened + 1, slots: inner))
            // 展开后并排的两块顶边一样高，算同一处。
            let before = inner.first { $0.id == place.id }?.minY
            let after = inner.first { $0.id == again.id }?.minY
            #expect(before != nil)
            #expect(after == before, "\(y)：原来在 \(place.id)，展开后在 \(again.id)")
        }
    }

    @Test("认下的那一处在原来的排法里就是原来那一点，左右两栏、块顶上还露着一条边时都一样")
    func sameLayoutGivesTheExactPointBack() throws {
        for slots in [outer, inner] {
            for y in stride(from: 505.0, through: 2100, by: 7) {
                let place = try #require(Policy.place(scrollY: y, slots: slots))
                let back = try #require(Policy.scrollY(for: place, slots: slots, viewportHeight: 620))
                #expect(abs(back - y) < 0.001, "从 \(y) 回到了 \(back)")
            }
        }
        // 右栏那一块自己认下的，不会换成左栏顶边一样高的那一块。
        let right = Policy.Place(id: "artists", offset: 40, height: 160)
        #expect(Policy.scrollY(for: right, slots: inner, viewportHeight: 620) == 1128)
        #expect(Policy.scrollY(for: right, slots: outer, viewportHeight: 620) == 2012)
    }

    @Test("只剩一条边露着的块不算正在看，看的是它下面那一块")
    func ignoresASliverAtTheTop() {
        // 「继续听」还剩 30 点露在顶上。
        #expect(Policy.place(scrollY: 670, slots: outer)?.id == "albums")
        #expect(Policy.place(scrollY: 600, slots: outer)?.id == "resume")
        // 滚过了最后一块也不会没有着落。
        #expect(Policy.place(scrollY: 5000, slots: outer)?.id == "artists")
        #expect(Policy.place(scrollY: 5000, slots: outer)?.fraction == 1)
    }

    @Test("并排的两块取左边那一栏的")
    func prefersTheLeadingColumn() {
        #expect(Policy.place(scrollY: 1100, slots: inner)?.id == "songs")
        #expect(Policy.place(scrollY: 1100, slots: inner.reversed())?.id == "songs")
    }

    @Test("停在顶上的封面、筛选那里时不挪")
    func staysAtTheTop() {
        #expect(Policy.place(scrollY: 0, slots: outer) == nil)
        #expect(Policy.place(scrollY: 480, slots: outer) == nil)
        #expect(Policy.place(scrollY: .nan, slots: outer) == nil)
        #expect(Policy.place(scrollY: 300, slots: []) == nil)
    }

    @Test("那一块没了、高度还是零时不挪")
    func missingSection() {
        let gone = Policy.Place(id: "removed", offset: 80, height: 200)
        #expect(Policy.scrollY(for: gone, slots: inner, viewportHeight: 620) == nil)
        let empty = [Slot(id: "albums", minX: 0, minY: 644, height: 0)]
        #expect(Policy.scrollY(for: .init(id: "albums", offset: 80, height: 200), slots: empty, viewportHeight: 620) == nil)
    }

    @Test("上沿还没到它顶边的，换了排法以后从顶边看起")
    func negativeOffsetStartsAtTheTopEdge() {
        let place = Policy.Place(id: "albums", offset: -21, height: 420)
        #expect(place.fraction < 0)
        #expect(Policy.scrollY(for: place, slots: outer, viewportHeight: 620) == 724)
        #expect(Policy.scrollY(for: place, slots: outer, viewportHeight: 0) == 724)
    }
}
