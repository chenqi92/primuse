import Foundation
import Testing
@testable import PrimuseKit

@Suite("Local podcast episode list")
struct LocalPodcastEpisodeListPolicyTests {
    private let day: TimeInterval = 86_400
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// 章节顺序(曲目号、文件名)就是 ep1…ep4;日期故意和它不一致。
    private func items(finished: Set<String> = [], positions: [String: TimeInterval] = [:]) -> [SpokenWordBookItem] {
        let dates: [String: TimeInterval?] = ["ep1": 0, "ep2": 3, "ep3": 1, "ep4": 2]
        return ["ep1", "ep2", "ep3", "ep4"].map { id in
            SpokenWordBookItem(
                id: id,
                title: id,
                duration: 1_800,
                position: positions[id],
                finishedAt: finished.contains(id) ? t0 : nil,
                addedAt: dates[id]!.map { t0.addingTimeInterval($0 * day) }
            )
        }
    }

    private func ids(_ items: [SpokenWordBookItem]) -> [String] { items.map(\.id) }

    @Test func newestFirstPutsTheLatestFileOnTop() {
        let ordered = LocalPodcastEpisodeListPolicy.ordered(items(), settings: .init(order: .newestFirst))
        #expect(ids(ordered) == ["ep2", "ep4", "ep3", "ep1"])
    }

    @Test func oldestFirstAndFileOrder() {
        #expect(ids(LocalPodcastEpisodeListPolicy.ordered(items(), settings: .init(order: .oldestFirst)))
            == ["ep1", "ep3", "ep4", "ep2"])
        #expect(ids(LocalPodcastEpisodeListPolicy.ordered(items(), settings: .init(order: .fileOrder)))
            == ["ep1", "ep2", "ep3", "ep4"])
    }

    @Test func reversedFileOrderPutsTheLastFileOnTopAndListensUpward() {
        let list = items(finished: ["ep3"])
        let reversed = LocalPodcastEpisodeListPolicy.ordered(list, settings: .init(order: .fileOrderReversed))
        #expect(ids(reversed) == ["ep4", "ep3", "ep2", "ep1"])
        // 和新的在上一样:点 ep2 之后往编号大的方向放,跳过听完的 ep3。
        #expect(ids(LocalPodcastEpisodeListPolicy.continuation(from: "ep2", in: reversed, order: .fileOrderReversed))
            == ["ep2", "ep4"])
        #expect(LocalPodcastEpisodeListPolicy.earlierUnfinishedIDs(than: "ep4", in: reversed, order: .fileOrderReversed)
            == ["ep1", "ep2"])
        #expect(LocalPodcastEpisodeListPolicy.startItemID(in: reversed, resumeItemID: nil, canContinue: false) == "ep4")
    }

    @Test func tappingFileOrderAgainFlipsTheDirection() {
        #expect(LocalPodcastEpisodeOrder.newestFirst.togglingFileOrder == .fileOrder)
        #expect(LocalPodcastEpisodeOrder.custom.togglingFileOrder == .fileOrder)
        #expect(LocalPodcastEpisodeOrder.fileOrder.togglingFileOrder == .fileOrderReversed)
        #expect(LocalPodcastEpisodeOrder.fileOrderReversed.togglingFileOrder == .fileOrder)
        // 电视按一下换下一种:倒序紧跟在正序后面。
        let cases = LocalPodcastEpisodeOrder.allCases
        #expect(cases.firstIndex(of: .fileOrderReversed) == cases.firstIndex(of: .fileOrder).map { $0 + 1 })
    }

    @Test func sameDateFallsBackToFileOrderAndUndatedGoLast() {
        let list = ["a", "b", "c", "d"].map { id in
            SpokenWordBookItem(id: id, title: id, duration: 60, addedAt: id == "c" ? nil : t0)
        }
        #expect(ids(LocalPodcastEpisodeListPolicy.ordered(list, settings: .init(order: .newestFirst)))
            == ["d", "b", "a", "c"])
        #expect(ids(LocalPodcastEpisodeListPolicy.ordered(list, settings: .init(order: .oldestFirst)))
            == ["a", "b", "d", "c"])
    }

    @Test func customOrderKeepsTheDraggedOrderAndPutsNewEpisodesOnTop() {
        var all = items()
        let settings = LocalPodcastShowSettings(order: .custom, customOrder: ["ep3", "gone", "ep1", "ep3"])
        // ep2、ep4 不在拖过的顺序里:新加进来的,按日期新的在上排在最前面。
        #expect(ids(LocalPodcastEpisodeListPolicy.ordered(all, settings: settings)) == ["ep2", "ep4", "ep3", "ep1"])
        all.append(SpokenWordBookItem(id: "ep5", title: "ep5", duration: 60, addedAt: t0.addingTimeInterval(9 * day)))
        #expect(ids(LocalPodcastEpisodeListPolicy.ordered(all, settings: settings)).first == "ep5")
    }

    @Test func filterSplitsPlayedFromUnplayed() {
        let list = items(finished: ["ep1"], positions: ["ep2": 60])
        #expect(ids(list.filter { LocalPodcastEpisodeFilter.unplayed.includes($0) }) == ["ep2", "ep3", "ep4"])
        #expect(ids(list.filter { LocalPodcastEpisodeFilter.played.includes($0) }) == ["ep1"])
        #expect(list.filter { LocalPodcastEpisodeFilter.all.includes($0) }.count == 4)
    }

    @Test func continuationRunsTowardNewerAndSkipsFinished() {
        let list = items(finished: ["ep4"])
        let newest = LocalPodcastEpisodeListPolicy.ordered(list, settings: .init(order: .newestFirst))
        // 列表 ep2 ep4 ep3 ep1;点 ep1 之后往新的方向:ep3,跳过听完的 ep4,再 ep2。
        #expect(ids(LocalPodcastEpisodeListPolicy.continuation(from: "ep1", in: newest, order: .newestFirst))
            == ["ep1", "ep3", "ep2"])
        // 点的这一集即使听完了也照放。
        #expect(ids(LocalPodcastEpisodeListPolicy.continuation(from: "ep4", in: newest, order: .newestFirst))
            == ["ep4", "ep2"])
        let files = LocalPodcastEpisodeListPolicy.ordered(list, settings: .init(order: .fileOrder))
        #expect(ids(LocalPodcastEpisodeListPolicy.continuation(from: "ep2", in: files, order: .fileOrder))
            == ["ep2", "ep3"])
        #expect(LocalPodcastEpisodeListPolicy.continuation(from: "missing", in: files, order: .fileOrder).isEmpty)
    }

    @Test func startItemPrefersResumeThenFirstUnfinishedInList() {
        let list = items(finished: ["ep2"])
        let newest = LocalPodcastEpisodeListPolicy.ordered(list, settings: .init(order: .newestFirst))
        #expect(LocalPodcastEpisodeListPolicy.startItemID(in: newest, resumeItemID: "ep3", canContinue: true) == "ep3")
        #expect(LocalPodcastEpisodeListPolicy.startItemID(in: newest, resumeItemID: "ep3", canContinue: false) == "ep4")
        let allDone = items(finished: ["ep1", "ep2", "ep3", "ep4"])
        #expect(LocalPodcastEpisodeListPolicy.startItemID(in: allDone, resumeItemID: nil, canContinue: false) == "ep1")
        #expect(LocalPodcastEpisodeListPolicy.startItemID(in: [], resumeItemID: nil, canContinue: false) == nil)
    }

    @Test func earlierEpisodesFollowTheListeningDirection() {
        let list = items(finished: ["ep3"])
        let newest = LocalPodcastEpisodeListPolicy.ordered(list, settings: .init(order: .newestFirst))
        // 收听先后 ep1 ep3 ep4 ep2:ep4 之前没听完的只有 ep1。
        #expect(LocalPodcastEpisodeListPolicy.earlierUnfinishedIDs(than: "ep4", in: newest, order: .newestFirst) == ["ep1"])
        let files = LocalPodcastEpisodeListPolicy.ordered(list, settings: .init(order: .fileOrder))
        #expect(LocalPodcastEpisodeListPolicy.earlierUnfinishedIDs(than: "ep4", in: files, order: .fileOrder) == ["ep1", "ep2"])
    }

    @Test func settingsRoundTripAndTolerateUnknownValues() throws {
        let settings = LocalPodcastShowSettings(order: .custom, filter: .played, customOrder: ["a", "b"])
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(LocalPodcastShowSettings.self, from: data) == settings)
        let reversed = LocalPodcastShowSettings(order: .fileOrderReversed)
        #expect(try JSONDecoder().decode(LocalPodcastShowSettings.self, from: JSONEncoder().encode(reversed)) == reversed)
        let future = Data(#"{"order":"byDuration","filter":"downloaded","customOrder":["x"]}"#.utf8)
        let decoded = try JSONDecoder().decode(LocalPodcastShowSettings.self, from: future)
        #expect(decoded == LocalPodcastShowSettings(order: .newestFirst, filter: .all, customOrder: ["x"]))
        #expect(try JSONDecoder().decode(LocalPodcastShowSettings.self, from: Data("{}".utf8)) == .default)
    }

    /// 整批导入的节目:日期几乎一样、先后随上传顺序乱掉,章节顺序也不对,编号只写在标题里(#573)。
    private func importedBatch() -> [SpokenWordBookItem] {
        let titles = ["048 真性情下", "002 钓之夏下", "010 蜀道难", "001 良辰美景", "002 钓之夏下"]
        return titles.enumerated().map { offset, title in
            SpokenWordBookItem(
                id: "e\(offset)",
                title: title,
                duration: 1_200,
                finishedAt: offset == 3 ? t0 : nil,
                addedAt: t0.addingTimeInterval(Double(offset))
            )
        }
    }

    @Test func titleOrderComparesTheNumbersInTitlesByValue() {
        let ordered = LocalPodcastEpisodeListPolicy.ordered(importedBatch(), settings: .init(order: .titleOrder))
        // 「010」在「048」前面;两集同名时保持章节顺序(e1 在 e4 前)。
        #expect(ids(ordered) == ["e3", "e1", "e4", "e2", "e0"])
        let plain = ["第10集", "第2集", "第1集"].map { SpokenWordBookItem(id: $0, title: $0, duration: 60) }
        #expect(ids(LocalPodcastEpisodeListPolicy.ordered(plain, settings: .init(order: .titleOrder)))
            == ["第1集", "第2集", "第10集"])
    }

    @Test func reversedTitleOrderPutsTheHighestNumberOnTopAndListensUpward() {
        let reversed = LocalPodcastEpisodeListPolicy.ordered(importedBatch(), settings: .init(order: .titleOrderReversed))
        #expect(ids(reversed) == ["e0", "e2", "e4", "e1", "e3"])
        // 倒序时播完往编号大的方向放,和按文件倒序一样;听完的 e3(001)不再排进来。
        #expect(ids(LocalPodcastEpisodeListPolicy.continuation(from: "e1", in: reversed, order: .titleOrderReversed))
            == ["e1", "e4", "e2", "e0"])
        #expect(ids(LocalPodcastEpisodeListPolicy.continuation(from: "e3", in: LocalPodcastEpisodeListPolicy.ordered(
            importedBatch(), settings: .init(order: .titleOrder)), order: .titleOrder)) == ["e3", "e1", "e4", "e2", "e0"])
    }

    @Test func tappingTitleOrderAgainFlipsTheDirection() {
        #expect(LocalPodcastEpisodeOrder.newestFirst.togglingTitleOrder == .titleOrder)
        #expect(LocalPodcastEpisodeOrder.fileOrder.togglingTitleOrder == .titleOrder)
        #expect(LocalPodcastEpisodeOrder.titleOrder.togglingTitleOrder == .titleOrderReversed)
        #expect(LocalPodcastEpisodeOrder.titleOrderReversed.togglingTitleOrder == .titleOrder)
        #expect(LocalPodcastEpisodeOrder.titleOrderReversed.listensInReverse)
        #expect(!LocalPodcastEpisodeOrder.titleOrder.listensInReverse)
        // 电视按一下换下一种:倒序紧跟在正序后面。
        let cases = LocalPodcastEpisodeOrder.allCases
        #expect(cases.firstIndex(of: .titleOrderReversed) == cases.firstIndex(of: .titleOrder).map { $0 + 1 })
    }

    @Test func titleOrderRoundTrips() throws {
        let settings = LocalPodcastShowSettings(order: .titleOrderReversed)
        #expect(try JSONDecoder().decode(LocalPodcastShowSettings.self, from: JSONEncoder().encode(settings)) == settings)
        #expect(String(decoding: try JSONEncoder().encode(LocalPodcastShowSettings(order: .titleOrder)), as: UTF8.self)
            .contains(#""order":"titleOrder""#))
    }

    @Test func addedDateTakesTheEarlierOfLibraryAndFileDates() {
        let scanned = t0
        let file = t0.addingTimeInterval(-30 * day)
        #expect(SpokenWordBookItem.addedDate(dateAdded: scanned, fileModified: file) == file)
        // 后来改过标签的文件:修改时间更新,仍按曲库第一次见到它的时间。
        #expect(SpokenWordBookItem.addedDate(dateAdded: scanned, fileModified: t0.addingTimeInterval(day)) == scanned)
        #expect(SpokenWordBookItem.addedDate(dateAdded: scanned, fileModified: nil) == scanned)
        // 服务器没报修改时间时给的 1970 不算。
        #expect(SpokenWordBookItem.addedDate(dateAdded: scanned, fileModified: Date(timeIntervalSince1970: 0)) == scanned)
    }
}
