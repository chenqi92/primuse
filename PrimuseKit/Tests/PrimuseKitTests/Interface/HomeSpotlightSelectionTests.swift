import Foundation
import Testing
@testable import PrimuseKit

@Suite("Home spotlight selection")
struct HomeSpotlightSelectionTests {
    private struct Item: Equatable {
        let id: String
        let name: String
        let played: Date?
    }

    private let items = [
        Item(id: "a", name: "Charlie", played: nil),
        Item(id: "b", name: "alpha", played: Date(timeIntervalSince1970: 100)),
        Item(id: "c", name: "Bravo", played: Date(timeIntervalSince1970: 300)),
        Item(id: "d", name: "Delta", played: nil),
    ]

    private func resolve(_ selection: HomeSpotlightSelection, limit: Int = 10) -> [String] {
        selection.resolve(items, limit: limit, id: \.id, name: \.name, lastListenedAt: \.played).map(\.id)
    }

    @Test("没挑过时按最近收听,没听过的按原顺序补在后面")
    func automaticRecent() {
        #expect(resolve(HomeSpotlightSelection()) == ["c", "b", "a", "d"])
        #expect(resolve(HomeSpotlightSelection(), limit: 3) == ["c", "b", "a"])
    }

    @Test("自定义顺序在自动时就是资料库顺序")
    func automaticCustomKeepsLibraryOrder() {
        #expect(resolve(HomeSpotlightSelection(order: .custom)) == ["a", "b", "c", "d"])
    }

    @Test("按名称不分大小写")
    func sortsByName() {
        #expect(resolve(HomeSpotlightSelection(order: .name)) == ["b", "c", "a", "d"])
    }

    @Test("挑过之后只放挑中的,自定义顺序照挑选顺序")
    func pinnedOnly() {
        let selection = HomeSpotlightSelection(order: .custom, pinnedIDs: ["d", "missing", "b"])
        #expect(resolve(selection) == ["d", "b"])
        var recent = selection
        recent.order = .recent
        #expect(resolve(recent) == ["b", "d"])
    }

    @Test("再点一次是取消,拖动与数组 move 语义一致")
    func togglingAndMoving() {
        var selection = HomeSpotlightSelection()
        selection.togglePin("a")
        selection.togglePin("b")
        selection.togglePin("c")
        #expect(selection.pinnedIDs == ["a", "b", "c"])
        selection.togglePin("b")
        #expect(selection.pinnedIDs == ["a", "c"])
        selection.togglePin("b")
        selection.movePinned(listed: selection.pinnedIDs, fromOffsets: IndexSet(integer: 0), toOffset: 3)
        #expect(selection.pinnedIDs == ["c", "b", "a"])
        selection.movePinned(listed: selection.pinnedIDs, fromOffsets: IndexSet(integer: 2), toOffset: 0)
        #expect(selection.pinnedIDs == ["a", "c", "b"])
        selection.prune(keeping: ["a", "b"])
        #expect(selection.pinnedIDs == ["a", "b"])
    }

    @Test("归档的、停用源里的列不出来:拖动时留在原位,有源停用着就不当成没了")
    func unlistedPicksAreKept() {
        var selection = HomeSpotlightSelection(order: .custom, pinnedIDs: ["a", "archived", "b", "off", "c"])
        selection.movePinned(listed: ["a", "b", "c"], fromOffsets: IndexSet(integer: 2), toOffset: 0)
        #expect(selection.pinnedIDs == ["c", "archived", "a", "off", "b"])

        selection.prune(keeping: ["a", "b", "c", "archived"], listsEverything: false)
        #expect(selection.pinnedIDs == ["c", "archived", "a", "off", "b"])
        selection.prune(keeping: ["a", "b", "c", "archived"])
        #expect(selection.pinnedIDs == ["c", "archived", "a", "b"])
    }

    @Test("存档往返,坏值退回默认,重复 id 去掉")
    func codableRoundTrip() {
        let selection = HomeSpotlightSelection(order: .name, pinnedIDs: ["x", "y"])
        #expect(HomeSpotlightSelection.decode(selection.encoded()) == selection)
        #expect(HomeSpotlightSelection.decode("") == HomeSpotlightSelection())
        let legacy = HomeSpotlightSelection.decode(#"{"order":"removed","pinnedIDs":["x","x","y"]}"#)
        #expect(legacy.order == .recent)
        #expect(legacy.pinnedIDs == ["x", "y"])
    }

    private func station(_ id: String, _ name: String, played: TimeInterval? = nil) -> RadioStation {
        RadioStation(
            id: id,
            name: name,
            streamURL: "https://example.com/\(id).mp3",
            lastPlayedAt: played.map(Date.init(timeIntervalSince1970:))
        )
    }

    @Test("首页电台大卡顺序不截断到 12，筛选取交集并在无命中时退回可见列表")
    func radioSpotlightOrderPreservesAllAndFallsBack() {
        let many = (1...15).map { station("s\($0)", String(format: "Station %02d", $0)) }
        #expect(HomeRadioSpotlightOrder(stations: many, selection: .init(order: .custom)).stationIDs == many.map(\.id))
        let reversedIDs = many.reversed().map(\.id)
        #expect(HomeRadioSpotlightOrder(stations: many, selection: .init(order: .custom, pinnedIDs: reversedIDs)).stationIDs == reversedIDs)

        let filtered = [station("a", "Charlie"), station("d", "Delta")]
        #expect(HomeRadioSpotlightOrder(stations: filtered, selection: .init(order: .custom, pinnedIDs: ["c", "d", "b"])).stationIDs == ["d"])
        #expect(HomeRadioSpotlightOrder(stations: filtered, selection: .init(order: .name, pinnedIDs: ["b", "c"])).stationIDs == ["a", "d"])
        #expect(HomeRadioSpotlightOrder(stations: [], selection: .init()).stationIDs.isEmpty)
    }

    @Test("仅更新 lastPlayedAt 不触发重排，可沿最近顺序连续切过 3 台以上并回绕；结构变化时触发刷新")
    func radioSpotlightOrderStableAcrossRecentPlayAndRefreshesOnChanges() {
        let initial = [
            station("a", "Alpha", played: 400),
            station("b", "Bravo", played: 300),
            station("c", "Charlie", played: 200),
            station("d", "Delta", played: 100),
        ]
        let selection = HomeSpotlightSelection(order: .recent)
        let order = HomeRadioSpotlightOrder(stations: initial, selection: selection)
        #expect(order.stationIDs == ["a", "b", "c", "d"])

        var stations = initial
        var selectedID: String? = "a"
        var visited: [String] = []
        for (stepIndex, offset) in [1, 1, 1, 1, -1, -1].enumerated() {
            let nextID = order.steppedID(selectedID: selectedID, playingID: selectedID, offset: offset)!
            visited.append(nextID)
            selectedID = nextID
            var updated = stations
            if let idx = updated.firstIndex(where: { $0.id == nextID }) {
                updated[idx].lastPlayedAt = Date(timeIntervalSince1970: Double(500 + stepIndex * 10))
            }
            #expect(!HomeRadioSpotlightOrder.needsRefresh(from: stations, to: updated))
            stations = updated
        }
        #expect(visited == ["b", "c", "d", "a", "d", "c"])

        var renamed = stations
        renamed[0].name = "Zulu"
        #expect(HomeRadioSpotlightOrder.needsRefresh(from: stations, to: renamed))
        #expect(HomeRadioSpotlightOrder.needsRefresh(from: stations, to: Array(stations.dropLast())))
        #expect(HomeRadioSpotlightOrder.needsRefresh(from: stations, to: Array(stations.reversed())))
        #expect(HomeRadioSpotlightOrder(stations: stations, selection: .init(order: .name)).stationIDs == ["a", "b", "c", "d"])
    }

    @Test("电台墙选中挑选之外的台时，大卡从首项展示并正常上下切台回绕")
    func radioSpotlightOrderHandlesOutOfPickWallSelection() {
        let stations = [
            station("a", "Alpha"),
            station("b", "Bravo"),
            station("c", "Charlie"),
            station("d", "Delta"),
        ]
        let order = HomeRadioSpotlightOrder(stations: stations, selection: .init(order: .custom, pinnedIDs: ["d", "b", "c"]))
        #expect(order.displayedID(selectedID: "a", playingID: "a") == "d")
        #expect(order.steppedID(selectedID: "a", playingID: "a", offset: 1) == "b")
        #expect(order.steppedID(selectedID: "a", playingID: "a", offset: -1) == "c")

        let single = HomeRadioSpotlightOrder(stations: stations, selection: .init(order: .custom, pinnedIDs: ["b"]))
        #expect(single.steppedID(selectedID: "a", playingID: "a", offset: 1) == nil)
    }
}
