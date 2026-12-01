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

struct ListeningStatsScopeTests {
    @Test func withAStatisticsServerTheViewIsAlwaysMerged() {
        // 没有可选的来源了：范围只看有没有启用的统计服务端，旧版本存下的选择不参与。
        #expect(ListeningStatsScope.isMerged(serverSourceIDs: ["nd-1"]))
        #expect(ListeningStatsScope.isMerged(serverSourceIDs: ["nd-1", "jf-2"]))
    }

    @Test func withoutAStatisticsServerTheViewIsThisDevicesHistory() {
        #expect(!ListeningStatsScope.isMerged(serverSourceIDs: []))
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

    @Test func theHomeCardRefreshesOnlyOnAnUnmeteredNetwork() {
        #expect(Policy.allowsBackgroundRefresh(surface: .homeCard, isOnUnmeteredNetwork: true))
        #expect(!Policy.allowsBackgroundRefresh(surface: .homeCard, isOnUnmeteredNetwork: false))
    }

    @Test func theStatisticsPageIsNotLimitedByTheNetwork() {
        #expect(Policy.allowsBackgroundRefresh(surface: .statisticsPage, isOnUnmeteredNetwork: false))
    }

    @Test func aServerThatKeepsFailingIsRetriedLessAndLessOften() {
        #expect(Policy.backoff(afterFailures: 0) == 0)
        #expect(Policy.backoff(afterFailures: 1) == 1_800)
        #expect(Policy.backoff(afterFailures: 3) == 7_200)
        #expect(Policy.backoff(afterFailures: 50) == 86_400)
        #expect(!Policy.allowsBackgroundRefresh(surface: .homeCard, isOnUnmeteredNetwork: true,
                                                consecutiveFailures: 3, sinceLastAttempt: 3_600))
        #expect(Policy.allowsBackgroundRefresh(surface: .homeCard, isOnUnmeteredNetwork: true,
                                               consecutiveFailures: 3, sinceLastAttempt: 7_201))
    }
}

