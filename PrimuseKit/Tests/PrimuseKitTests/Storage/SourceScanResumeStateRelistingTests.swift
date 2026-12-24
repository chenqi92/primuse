import Foundation
import Testing
@testable import PrimuseKit

@Suite("Relisting folders in a paused scan")
struct SourceScanResumeStateRelistingTests {
    private static func item(_ path: String, isDirectory: Bool, seen: Bool = true, songIDs: [String] = []) -> SourceSyncIndexedItem {
        SourceSyncIndexedItem(
            stableKey: "path:\(path.lowercased())", path: path, parentPath: (path as NSString).deletingLastPathComponent,
            isDirectory: isDirectory, songIDs: songIDs, size: 0, modifiedDate: nil, revision: nil, seenEpoch: seen ? 1 : 0
        )
    }

    private static let index = Dictionary(uniqueKeysWithValues: [
        item("/Music", isDirectory: true), item("/Music/Disc", isDirectory: true), item("/Music/Disc/Bonus", isDirectory: true),
        item("/Music/Discography", isDirectory: true), item("/Music/Later", isDirectory: true, seen: false),
        item("/Music/Disc/Sample.wav", isDirectory: false, songIDs: ["track-1"]),
    ].map { ($0.stableKey, $0) })

    @Test("A rescanned folder goes back to the queue once and keeps the progress")
    func relistsFoldersInAWalk() {
        var log = SourceScanWalkLog()
        for (key, item) in Self.index { log.updateValue(item, forKey: key) }
        log.insertSongID("track-1")
        var state = SourceScanResumeState(pendingDirectories: ["/Music/Later"], walkLog: log)
        let relisted = state.relist(["/Music/Disc", "/Music/Later"])
        #expect(relisted)
        #expect(state.pendingDirectories == ["/Music/Later", "/Music/Disc"])
        #expect(state.walkLog.songIDSet() == ["track-1"])
        #expect(state.index == Self.index)
        let again = state.relist(["/Music/Disc"])
        #expect(!again)

        // 走完了、只差收尾提交的也要重新列。
        var finished = SourceScanResumeState(pendingDirectories: [], walkLog: log)
        let reopened = finished.relist(["/Music/Disc"])
        #expect(reopened)
        #expect(finished.pendingDirectories == ["/Music/Disc"])

        var unusable = SourceScanResumeState(schemaVersion: 1, pendingDirectories: ["/Music/Later"])
        let ignored = unusable.relist(["/Music/Disc"])
        #expect(!ignored)
    }

    /// 停着的进度:`/Music` 和 `/Music/Disc` 列过了(那时只有七轨),`/Music/Disc/Bonus`、`/Music/Later` 还没列。
    private static func paused() -> SourceScanResumeState {
        var log = SourceScanWalkLog()
        for (key, item) in index { log.updateValue(item, forKey: key) }
        log.insertSongIDs(["track-1", "elsewhere"])
        return SourceScanResumeState(pendingDirectories: ["/Music/Later", "/Music/Disc/Bonus", "/Music/Disc"], walkLog: log)
    }

    /// 单独重扫 `/Music/Disc` 之后的整份索引:这一轮列到的条目记着新的轮次,读不出来的那一条留着旧的。
    private static func rescanned(epoch: Int64) -> SourceSyncIndex {
        func entry(_ path: String, songIDs: [String], epoch: Int64, isDirectory: Bool = false) -> SourceSyncIndexedItem {
            SourceSyncIndexedItem(stableKey: "path:\(path.lowercased())", path: path, parentPath: (path as NSString).deletingLastPathComponent,
                                  isDirectory: isDirectory, songIDs: songIDs, size: 1, modifiedDate: nil, revision: nil, seenEpoch: epoch)
        }
        var result = SourceSyncIndex()
        for item in [
            entry("/Music/Disc", songIDs: [], epoch: 1, isDirectory: true),
            entry("/Music/Disc/Sample.wav", songIDs: ["track-1", "track-2"], epoch: epoch),
            entry("/Music/Disc/Kept.strm", songIDs: ["stream"], epoch: 1),
            entry("/Music/Disc/Bonus", songIDs: [], epoch: epoch, isDirectory: true),
            entry("/Music/Disc/Bonus/Extra.wav", songIDs: ["extra"], epoch: epoch),
            entry("/Music/Discography/Other.wav", songIDs: ["other"], epoch: 1),
        ] { result[item.stableKey] = item }
        return result
    }

    private static func isInside(_ path: String) -> Bool { path == "/Music/Disc" || path.hasPrefix("/Music/Disc/") }

    @Test("What a finished folder rescan listed is not listed again by the paused scan")
    func absorbsAFinishedFolderRescan() {
        var state = Self.paused()
        let outdated = state.absorb(
            Self.rescanned(epoch: 9), epoch: 9, coversEverything: false,
            unpublished: ["track-1", "extra", "elsewhere"], isInside: Self.isInside
        )
        #expect(outdated == ["track-1", "extra"], "rows of the rescanned folder are older than what the rescan committed")
        #expect(state.pendingDirectories == ["/Music/Later"])
        #expect(state.walkLog.songIDSet() == ["track-1", "track-2", "stream", "extra", "elsewhere"])
        #expect(state.index["path:/music/disc/sample.wav"]?.songIDs == ["track-1", "track-2"])
        #expect(state.index["path:/music/disc/bonus/extra.wav"] != nil)
        #expect(state.index["path:/music/disc/kept.strm"]?.songIDs == ["stream"])
        #expect(state.index["path:/music/discography/other.wav"] == nil, "only the rescanned folder is taken over")
        #expect(state.index["path:/music/later"] != nil)
    }

    @Test("A rescan of everything leaves the paused scan nothing but its last step")
    func absorbsARescanOfTheScanRoot() {
        var state = Self.paused()
        let outdated = state.absorb(Self.rescanned(epoch: 9), epoch: 9, coversEverything: true, unpublished: ["elsewhere"]) { _ in true }
        #expect(outdated == ["elsewhere"])
        #expect(state.pendingDirectories.isEmpty)
        #expect(state.isUsable)
        #expect(state.walkLog.songIDSet() == ["track-1", "track-2", "stream", "extra", "other"])

        // 重写的条目很多时并成一段,断点不必每次都写一份「哪些键过时了」的清单。
        var log = SourceScanWalkLog()
        var index = SourceSyncIndex()
        for number in 0..<3_000 {
            let path = "/Music/Disc/\(number).wav"
            let item = SourceSyncIndexedItem(stableKey: "path:\(path)", path: path, parentPath: "/Music/Disc", isDirectory: false,
                                             songIDs: ["\(number)"], size: 1, modifiedDate: nil, revision: nil, seenEpoch: 9)
            log.updateValue(item, forKey: item.stableKey)
            index[item.stableKey] = item
        }
        var large = SourceScanResumeState(pendingDirectories: ["/Music/Later"], walkLog: log)
        let unread = large.absorb(index, epoch: 9, coversEverything: false, isInside: Self.isInside)
        #expect(unread.isEmpty)
        #expect(large.walkLog.shadowedKeys.isEmpty)
        #expect(large.walkLog.indexCount == 3_000)
        #expect(large.walkLog.songIDSet().count == 3_000)
    }

    @Test("Apple TV also forgets that the folder and its subfolders were finished")
    func reopensFinishedFolders() throws {
        var state = SourceScanResumeState(pendingDirectories: ["/Music/Later"], encounteredSongIDs: ["track-1"], index: Self.index)
        let reopened = state.reopenAndRelist("/Music/Disc")
        #expect(reopened)
        #expect(state.pendingDirectories == ["/Music/Later", "/Music/Disc"])
        let finished = Set(state.index.values.filter { $0.isDirectory && $0.seenEpoch > 0 }.map(\.path))
        #expect(finished == ["/Music", "/Music/Discography"])
        let decoded = try JSONDecoder().decode(SourceScanResumeState.self, from: JSONEncoder().encode(state))
        #expect(decoded.pendingDirectories == state.pendingDirectories)

        // 没有东西要续扫的断点不动。
        var idle = SourceScanResumeState(pendingDirectories: [], index: Self.index)
        let untouched = idle.reopenAndRelist("/Music/Disc")
        #expect(!untouched)
        #expect(idle.index == Self.index)
        let rescanned = SourceScanResumeState(pendingDirectories: [], index: Self.index)
        let replaced = idle.absorb(rescanned, folder: "/Music/Disc")
        #expect(!replaced)
    }

    @Test("Apple TV counts the folder as finished once its rescan is committed")
    func appleTVTakesOverAFinishedFolderRescan() {
        var state = SourceScanResumeState(pendingDirectories: ["/Music/Later"], encounteredSongIDs: ["track-1", "elsewhere"], index: Self.index)
        state.index["path:/music/disc"]?.displayName = "Disc"
        let reopened = state.reopenAndRelist("/Music/Disc")
        #expect(reopened)
        let listed = SourceScanResumeState(pendingDirectories: [], encounteredSongIDs: ["track-2"], index: Dictionary(uniqueKeysWithValues: [
            Self.item("/Music/Disc", isDirectory: true), Self.item("/Music/Disc/New.wav", isDirectory: false, songIDs: ["track-2"]),
            Self.item("/Music/Disc/Extra", isDirectory: true), Self.item("/Music/Outside.wav", isDirectory: false, songIDs: ["outside"]),
        ].map { ($0.stableKey, $0) }))
        let absorbed = state.absorb(listed, folder: "/Music/Disc")
        #expect(absorbed)
        #expect(state.pendingDirectories == ["/Music/Later"])
        #expect(state.index["path:/music/disc"]?.seenEpoch == 1)
        #expect(state.index["path:/music/disc"]?.displayName == "Disc")
        #expect(state.index["path:/music/disc/new.wav"]?.songIDs == ["track-2"])
        #expect(state.index["path:/music/disc/sample.wav"] == nil, "what the rescan no longer found is gone")
        #expect(state.index["path:/music/disc/bonus"] == nil)
        #expect(state.index["path:/music/discography"]?.seenEpoch == 1)
        #expect(state.index["path:/music/outside.wav"] == nil, "only the folder itself is taken over")
        #expect(state.encounteredSongIDs == ["track-1", "track-2", "elsewhere"])

        // 停着的只差这个文件夹里的:留它这一层待列,不然电视会把那次扫描当成已经扫完了;它下面的不用再走。
        var last = SourceScanResumeState(pendingDirectories: ["/Music/Disc", "/Music/Disc/Bonus"], index: Self.index)
        let finished = last.absorb(listed, folder: "/Music/Disc")
        #expect(finished)
        #expect(last.pendingDirectories == ["/Music/Disc"])
        #expect(last.index["path:/music/disc"]?.seenEpoch == 0)
        #expect(last.index["path:/music/disc/extra"]?.seenEpoch == 1)
        #expect(last.index["path:/music/disc/new.wav"]?.songIDs == ["track-2"])
    }

    @Test("A folder above the selected ones stands for the selected ones only")
    func appleTVKeepsAPausedScanInsideItsSelection() {
        let selected = ["/Music/A", "/Music/B"]
        #expect(TVFolderRescanPolicy.folders("/Music/A/Live", within: selected) == ["/Music/A/Live"])
        #expect(TVFolderRescanPolicy.folders("/Music/B", within: selected) == ["/Music/B"])
        #expect(TVFolderRescanPolicy.folders("/Music", within: selected) == selected)
        #expect(TVFolderRescanPolicy.folders("/", within: selected) == selected)
        #expect(TVFolderRescanPolicy.folders("/Music/AB", within: selected).isEmpty)
        #expect(TVFolderRescanPolicy.folders("/", within: ["/"]) == ["/"])
        #expect(TVFolderRescanPolicy.folders("/Music", within: ["/"]) == ["/Music"])
    }
}
