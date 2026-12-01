import Foundation
import Testing
@testable import PrimuseKit

struct MergedListeningHistoryTests {
    private typealias Local = MergedListeningHistory.LocalPlay
    private typealias Server = MergedListeningHistory.ServerPlay

    private func local(_ key: String = "s", at start: TimeInterval, listened: TimeInterval = 200, length: TimeInterval? = 200) -> Local {
        Local(songKey: key, start: start, listenedSeconds: listened, trackLength: length)
    }

    private func server(_ ref: Int, _ key: String = "s", at time: TimeInterval) -> Server {
        Server(ref: ref, songKey: key, time: time)
    }

    @Test func aPrimusePlayOnBothSidesCountsOnce() throws {
        // 本机 1000 开始，听了 200 秒；服务端在听过一半时（1100）收到报告。
        let result = try MergedListeningHistory.serverPlaysToKeep(
            local: [local(at: 1000)], server: [server(1, at: 1100)]
        )
        #expect(result.keptRefs.isEmpty)
        #expect(result.matchedCount == 1)
    }

    @Test func aPlayFromAnotherClientIsKept() throws {
        let result = try MergedListeningHistory.serverPlaysToKeep(
            local: [local(at: 1000)], server: [server(1, at: 1100), server(2, at: 90_000)]
        )
        #expect(result.keptRefs == [2])
    }

    @Test func backToBackRepeatsEachMatchTheirOwnServerPlay() throws {
        // 同一首连听两遍：第二遍从 1200 开始。两条服务端记录各认各的，谁也不多算。
        let result = try MergedListeningHistory.serverPlaysToKeep(
            local: [local(at: 1000), local(at: 1200)],
            server: [server(1, at: 1100), server(2, at: 1300)]
        )
        #expect(result.keptRefs.isEmpty)
        #expect(result.matchedCount == 2)
    }

    @Test func aServerPlayStampedOnTheNextRepeatIsNotStolenByTheEarlierOne() throws {
        // 第一遍没有报告（没到阈值），服务端只有第二遍的那条：不能被第一遍认走而让第二遍落单。
        let result = try MergedListeningHistory.serverPlaysToKeep(
            local: [local(at: 1000, listened: 40, length: 200), local(at: 1200)],
            server: [server(1, at: 1300)]
        )
        #expect(result.keptRefs.isEmpty)
        #expect(result.matchedCount == 1)
    }

    @Test func aPauseOfFourMinutesIsStillOneListen() throws {
        // 听了 200 秒，中途停了 4 分钟：报告在 1000 + 100 + 240 = 1340。
        let result = try MergedListeningHistory.serverPlaysToKeep(
            local: [local(at: 1000)], server: [server(1, at: 1340)]
        )
        #expect(result.keptRefs.isEmpty)
    }

    @Test func aServerPlayTwentyMinutesAfterAShortLocalPlayIsAnotherListen() throws {
        let result = try MergedListeningHistory.serverPlaysToKeep(
            local: [local(at: 1000, listened: 60, length: nil)], server: [server(1, at: 1000 + 1200)]
        )
        #expect(result.keptRefs == [1])
        #expect(result.matchedCount == 0)
    }

    @Test func aServerPlayJustOutsideTheWindowIsKept() throws {
        let end = 1000.0 + 200 + MergedListeningHistory.lateTolerance
        let result = try MergedListeningHistory.serverPlaysToKeep(
            local: [local(at: 1000)], server: [server(1, at: end + 1), server(2, at: end)]
        )
        #expect(result.keptRefs == [1])
        let before = 1000.0 - MergedListeningHistory.earlyTolerance
        let early = try MergedListeningHistory.serverPlaysToKeep(
            local: [local(at: 1000)], server: [server(1, at: before - 1)]
        )
        #expect(early.keptRefs == [1])
    }

    @Test func aServerClockSixtySecondsEarlyStillMatches() throws {
        let result = try MergedListeningHistory.serverPlaysToKeep(
            local: [local(at: 1000)], server: [server(1, at: 940)]
        )
        #expect(result.keptRefs.isEmpty)
    }

    @Test func exactRepeatsOnTheServerAreDroppedBeforeMatching() throws {
        // 超时重发的报告被服务端存了两次：一次对上本机，另一条不能再算成别的收听。
        let result = try MergedListeningHistory.serverPlaysToKeep(
            local: [local(at: 1000)],
            server: [server(1, at: 1100), server(2, at: 1100), server(3, at: 50_000), server(4, at: 50_000)]
        )
        #expect(result.keptRefs == [3])
        #expect(result.repeatCount == 2)
    }

    @Test func aLocalPlayThatNeverReachedTheServerIsNotAMatch() throws {
        // 本机听了但没到「算作听过」的线，服务端没有记录：本机的照算，服务端没有要留的。
        let result = try MergedListeningHistory.serverPlaysToKeep(local: [local(at: 1000, listened: 31)], server: [])
        #expect(result.keptRefs.isEmpty)
        #expect(result.matchedCount == 0)
    }

    @Test func differentSongsNeverMatchEachOther() throws {
        let result = try MergedListeningHistory.serverPlaysToKeep(
            local: [local("a", at: 1000)], server: [server(1, "b", at: 1100)]
        )
        #expect(result.keptRefs == [1])
    }

    @Test func aLocalPlayAbsorbsAtMostOneServerPlay() throws {
        let result = try MergedListeningHistory.serverPlaysToKeep(
            local: [local(at: 1000)], server: [server(1, at: 1050), server(2, at: 1100)]
        )
        #expect(result.keptRefs == [2])
    }

    @Test func countOnlyServersGiveTheLargerOfTheTwoNeverTheSum() {
        let excess = MergedListeningHistory.allTimeExcess(
            serverCounts: ["a": 7, "b": 2, "c": 4], mergedCounts: ["a": 3, "b": 5]
        )
        #expect(excess == ["a": 4, "c": 4])
    }

    @Test func twoHundredThousandServerPlaysAgainstFiveThousandLocalEntriesFinish() throws {
        // 五千首歌各一条本机播放；服务端二十万条：每首歌的本机播放对上服务端的一条，其余都是别处的播放。
        var locals: [Local] = []
        var servers: [Server] = []
        for song in 0..<5_000 {
            let start = Double(1_000_000 + song * 1_000)
            locals.append(local("song\(song)", at: start))
            servers.append(server(servers.count, "song\(song)", at: start + 100))
        }
        for index in 0..<195_000 {
            servers.append(server(servers.count, "song\(index % 5_000)", at: Double(10_000_000 + index * 7)))
        }
        let result = try MergedListeningHistory.serverPlaysToKeep(local: locals, server: servers)
        #expect(result.matchedCount == 5_000)
        #expect(result.keptRefs.count == 195_000)
        #expect(result.keptRefs.first == 5_000)
    }

    @Test func aCancelledTaskStopsTheMatching() async {
        let servers = (0..<50_000).map { server($0, "s\($0 % 10)", at: Double($0)) }
        let task = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try MergedListeningHistory.serverPlaysToKeep(local: [], server: servers)
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        #expect(await task.value)
    }
}

struct ListeningStatsSourceChoiceTests {
    private let servers = ["nd-1", "jf-2"]

    @Test func emptyOrMissingStoredValueIsAll() {
        #expect(ListeningStatsSourceChoice.resolve(storedValue: "", serverSourceIDs: servers) == .all)
        #expect(ListeningStatsSourceChoice.resolve(storedValue: "", serverSourceIDs: servers).isMerged)
    }

    @Test func thisDeviceHasItsOwnStoredValue() {
        #expect(ListeningStatsSourceChoice.resolve(storedValue: "device", serverSourceIDs: servers) == .device)
        #expect(ListeningStatsSourceChoice.device.storageValue == "device")
        #expect(ListeningStatsSourceChoice.all.storageValue == "")
        #expect(!ListeningStatsSourceChoice.device.isMerged)
    }

    @Test func anExplicitServerChoiceIsPreserved() {
        #expect(ListeningStatsSourceChoice.resolve(storedValue: "jf-2", serverSourceIDs: servers) == .server("jf-2"))
        #expect(ListeningStatsSourceChoice.server("jf-2").storageValue == "jf-2")
    }

    @Test func aVanishedServerFallsBackToAll() {
        #expect(ListeningStatsSourceChoice.resolve(storedValue: "gone", serverSourceIDs: servers) == .all)
    }

    @Test func withoutAnyStatisticsServerEverythingIsThisDevice() {
        #expect(ListeningStatsSourceChoice.resolve(storedValue: "", serverSourceIDs: []) == .device)
        #expect(ListeningStatsSourceChoice.resolve(storedValue: "nd-1", serverSourceIDs: []) == .device)
        #expect(ListeningStatsSourceChoice.resolve(storedValue: "device", serverSourceIDs: []) == .device)
    }
}

struct ServerListeningSongResolverTests {
    private func song(_ id: String, path: String, source: String) -> Song {
        Song(id: id, title: id, fileFormat: .flac, filePath: path, sourceID: source)
    }

    @Test func resolutionOrderIsContentSongIDThenRemoteIDThenContentIDThenSyntheticID() throws {
        let byContent = song("lib-content", path: "/a/other.flac", source: "nd")
        let byRemote = song("lib-remote", path: "/b/remote-1.flac", source: "nd")
        let otherSource = song("lib-foreign", path: "/c/remote-2.flac", source: "elsewhere")
        let resolver = try #require(ServerListeningSongResolver(
            sourceID: "nd", librarySongs: [byContent, byRemote, otherSource]
        ))

        // 服务端给的歌曲 ID 在曲库里：它优先于文件名认出来的那首。
        let first = resolver.resolve("remote-1", ServerListeningContent(songID: "lib-content", filePath: "/a/other.flac"))
        #expect(first.id == "lib-content")
        #expect(first.song?.id == "lib-content")
        // 没有内容信息：按「文件名去扩展名 = 远端 ID」认本来源的歌。
        #expect(resolver.resolve("remote-1", nil).id == "lib-remote")
        // 别的来源的歌不按文件名认。
        #expect(resolver.resolve("remote-2", nil).id == "nd:remote-2")
        // 曲库里没有，但服务端给了歌曲 ID：用它，没有歌曲对象。
        let unknown = resolver.resolve("remote-3", ServerListeningContent(songID: "ghost", filePath: "/g.flac"))
        #expect(unknown.id == "ghost")
        #expect(unknown.song == nil)
        // 什么都没有：来源 ID 加远端 ID。
        #expect(resolver.resolve("remote-3", nil).id == "nd:remote-3")
    }
}

struct ServerListeningPlayIndexTests {
    private func event(_ id: String, _ track: String, at time: TimeInterval) -> ServerListeningEvent {
        ServerListeningEvent(id: id, remoteTrackID: track, title: track, playedAt: Date(timeIntervalSince1970: time))
    }

    @Test func playsAreSortedByTimeWithExactRepeatsDroppedAndWindowsFoundByBinarySearch() throws {
        let index = try ServerListeningPlayIndex(
            events: [event("a", "t1", at: 300), event("b", "t2", at: 100), event("c", "t1", at: 300), event("d", "t1", at: 200)],
            songKey: { $0.remoteTrackID }
        )
        #expect(index.times == [100, 200, 300])
        #expect(index.count == 3)
        #expect(index.songKey(at: 0) == "t2")
        #expect(index.eventPositions.map(Int.init) == [1, 3, 0], "The earlier of two exact repeats is the one kept")
        #expect(index.firstPosition(atOrAfter: 150) == 1)
        #expect(index.firstPosition(atOrAfter: 200) == 1)
        #expect(index.firstPosition(atOrAfter: 301) == 3)
        #expect(index.firstPosition(atOrAfter: -5) == 0)
        let fromOne = try index.plays(from: 1)
        let fromEnd = try index.plays(from: 3)
        #expect(fromOne.map(\.ref) == [1, 2])
        #expect(fromEnd.isEmpty)
    }

    @Test func samePlayOnDifferentSongsAtOneInstantIsNotARepeat() throws {
        let index = try ServerListeningPlayIndex(
            events: [event("a", "t1", at: 100), event("b", "t2", at: 100)], songKey: { $0.remoteTrackID }
        )
        #expect(index.count == 2)
    }

    @Test func oneMillionPlaysTakeSixteenBytesEachInTheArrays() throws {
        let events = (0..<1_000_000).map { event("e\($0)", "t\($0 % 20_000)", at: Double($0)) }
        let index = try ServerListeningPlayIndex(events: events, songKey: { $0.remoteTrackID })
        #expect(index.count == 1_000_000)
        #expect(index.songKeys.count == 20_000)
        #expect(index.arrayByteCount == 16_000_000)
        #expect(index.firstPosition(atOrAfter: 999_999) == 999_999)
    }
}

struct MergedListeningRefreshPolicyTests {
    typealias Policy = MergedListeningRefreshPolicy

    @Test func allOnTheHomeCardRefreshesOnlyOnAnUnmeteredNetwork() {
        #expect(Policy.allowsBackgroundRefresh(choice: .all, surface: .homeCard, isOnUnmeteredNetwork: true))
        #expect(!Policy.allowsBackgroundRefresh(choice: .all, surface: .homeCard, isOnUnmeteredNetwork: false))
    }

    @Test func anExplicitChoiceAndTheStatisticsPageAreNotLimitedByTheNetwork() {
        #expect(Policy.allowsBackgroundRefresh(choice: .server("nd"), surface: .homeCard, isOnUnmeteredNetwork: false))
        #expect(Policy.allowsBackgroundRefresh(choice: .device, surface: .homeCard, isOnUnmeteredNetwork: false))
        #expect(Policy.allowsBackgroundRefresh(choice: .all, surface: .statisticsPage, isOnUnmeteredNetwork: false))
    }

    @Test func aServerThatKeepsFailingIsRetriedLessAndLessOften() {
        #expect(Policy.backoff(afterFailures: 0) == 0)
        #expect(Policy.backoff(afterFailures: 1) == 1_800)
        #expect(Policy.backoff(afterFailures: 3) == 7_200)
        #expect(Policy.backoff(afterFailures: 50) == 86_400)
        #expect(!Policy.allowsBackgroundRefresh(choice: .all, surface: .homeCard, isOnUnmeteredNetwork: true,
                                                consecutiveFailures: 3, sinceLastAttempt: 3_600))
        #expect(Policy.allowsBackgroundRefresh(choice: .all, surface: .homeCard, isOnUnmeteredNetwork: true,
                                               consecutiveFailures: 3, sinceLastAttempt: 7_201))
        #expect(Policy.allowsBackgroundRefresh(choice: .server("nd"), surface: .homeCard, isOnUnmeteredNetwork: true,
                                               consecutiveFailures: 9, sinceLastAttempt: 1))
    }
}

struct StatisticsPageBranchSelectionTests {
    private let servers = ["nd-1", "jf-2"]

    @Test func storedValuesAndTheLocalHistoryShortcutPickTheRightBranch() {
        func choice(_ stored: String, forcesDevice: Bool = false, servers ids: [String]? = nil) -> ListeningStatsSourceChoice {
            .resolve(storedValue: stored, serverSourceIDs: ids ?? servers, forcesDevice: forcesDevice)
        }
        #expect(choice("") == .all)
        #expect(choice("device") == .device)
        #expect(choice("nd-1") == .server("nd-1"))
        #expect(choice("gone") == .all)
        #expect(choice("", forcesDevice: true) == .device)
        #expect(choice("nd-1", forcesDevice: true) == .device)
        #expect(choice("", servers: []) == .device)
        // 只有「全部」走合并页面，其余沿用原来的本机页面和服务端页面。
        #expect([choice(""), choice("gone")].allSatisfy { $0.isMerged })
        #expect(![choice("device"), choice("nd-1"), choice("", forcesDevice: true)].contains { $0.isMerged })
    }
}
