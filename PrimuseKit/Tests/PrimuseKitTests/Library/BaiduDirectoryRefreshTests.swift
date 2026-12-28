import Foundation
import Testing
@testable import PrimuseKit

struct BaiduDirectoryRefreshTests {
    private let now = Date(timeIntervalSince1970: 1_850_000_000)

    private func entry(_ id: Int64, _ path: String, directory: Bool = true) -> SourceSyncIndexedItem {
        SourceSyncIndexedItem(stableKey: "baidu:\(id)", path: path, displayName: (path as NSString).lastPathComponent,
                              parentPath: (path as NSString).deletingLastPathComponent, isDirectory: directory,
                              songIDs: directory ? [] : ["old"], size: 0, modifiedDate: now.addingTimeInterval(-120), revision: nil)
    }

    private func baseline() -> SourceSyncState {
        var index = SourceSyncIndex()
        for row in [entry(1, "/root/a"), entry(2, "/root/a/b"), entry(3, "/root/c"),
                    entry(4, "/root/a/b/file", directory: false), entry(5, "/root/c/other", directory: false)] {
            index[row.stableKey] = row
        }
        return SourceSyncState(sourceID: "id", scopeFingerprint: "scope", cursors: BaiduDirectoryRefresh.marker(start: now.addingTimeInterval(-30)),
                               index: index, scanEpoch: 1)
    }

    @Test func grandchildChangedWhileBothAncestorsAreStable() async throws {
        let base = baseline()
        let state = BaiduSnapshotResumeState(baselineScanEpoch: 1, roots: ["/root"], createdAt: now)
        let result = try await BaiduDirectoryRefresh.prepare(state, baseline: base) { ids in
            #expect(ids == [1, 2, 3])
            return ids.reversed().map { id in
                let item = base.index["baidu:\(id)"]!
                return .init(id: id, path: item.path, modified: id == 2 ? now : item.modifiedDate!)
            }
        }
        #expect(Set(result.pendingDirectories) == ["/root", "/root/a/b"])
        #expect(result.visitedDirectories == ["/root/a", "/root/c"])
        #expect(result.snapshot["baidu:4"] == nil)
        #expect(result.snapshot["baidu:5"]?.songIDs == ["old"])
        #expect(result.snapshot["baidu:2"]?.modifiedDate == now)
        let roundTrip = try JSONDecoder().decode(BaiduSnapshotResumeState.self, from: JSONEncoder().encode(result))
        #expect(roundTrip == result)
    }

    @Test func cachedParentDoesNotHideChangedChildrenOrMoves() async throws {
        let input = Dictionary(uniqueKeysWithValues: (1...163).map { (Int64($0), "/dir/\($0)") })
        let result = try await BaiduDirectoryRefresh.checkChildren(input) { ids in
            #expect(ids.count <= 80)
            return ids.reversed().map { id in
                .init(id: id, path: "/dir/\(id)", modified: id == 163 ? now : now.addingTimeInterval(-100))
            }
        }
        #expect(result?.count == 163)
        #expect(result?["/dir/163"]?.modified == now)
        let moved = try await BaiduDirectoryRefresh.checkChildren([1: "/dir/child"]) { ids in
            [.init(id: 1, path: "/other/child", modified: now)]
        }
        #expect(moved == nil)
    }

    @Test func deletedOrMovedFolderAndMissingPassRevalidateOnlyAffectedParentsWhileDuplicateFailsClosed() async throws {
        let state = BaiduSnapshotResumeState(baselineScanEpoch: 1, roots: ["/root"], createdAt: now)
        let base = baseline()

        // Deleted folder (/root/c omitted by filemetas) re-lists /root while keeping /root/a and /root/a/b seeded.
        let deletedResult = try await BaiduDirectoryRefresh.prepare(state, baseline: base) { ids in
            ids.filter { $0 != 3 }.map { id in
                let item = base.index["baidu:\(id)"]!
                return BaiduDirectoryRefresh.Metadata(id: id, path: item.path, modified: item.modifiedDate!)
            }
        }
        #expect(deletedResult.visitedDirectories == ["/root/a", "/root/a/b"])
        #expect(Set(deletedResult.pendingDirectories) == ["/root"])
        #expect(deletedResult.snapshot["baidu:5"] == nil)
        #expect(deletedResult.snapshot["baidu:4"]?.songIDs == ["old"])

        // Moved folder (/root/a/b moved outside to /other) re-lists /root/a while keeping /root/c seeded.
        let movedResult = try await BaiduDirectoryRefresh.prepare(state, baseline: base) { ids in
            ids.map { id in
                let item = base.index["baidu:\(id)"]!
                if id == 2 { return BaiduDirectoryRefresh.Metadata(id: 2, path: "/other", modified: now) }
                return BaiduDirectoryRefresh.Metadata(id: id, path: item.path, modified: item.modifiedDate!)
            }
        }
        #expect(movedResult.visitedDirectories == ["/root/c"])
        #expect(Set(movedResult.pendingDirectories) == ["/root", "/root/a"])
        #expect(movedResult.snapshot["baidu:4"] == nil)
        #expect(movedResult.snapshot["baidu:5"]?.songIDs == ["old"])

        // Duplicate fs_id in response still fails closed to the unmodified queue.
        let duplicateResult = try await BaiduDirectoryRefresh.prepare(state, baseline: base) { ids in
            var rows = ids.map { id in
                let item = base.index["baidu:\(id)"]!
                return BaiduDirectoryRefresh.Metadata(id: id, path: item.path, modified: item.modifiedDate!)
            }
            rows[1] = rows[0]
            return rows
        }
        #expect(duplicateResult == state)

        // Pending deletion confirmation re-lists only the parent of missingStableKeys (/root/a/b), keeping /root/c seeded.
        var pending = base
        pending.missingStableKeys = ["baidu:4": 1]
        let confirmResult = try await BaiduDirectoryRefresh.prepare(state, baseline: pending) { ids in
            ids.map { id in
                let item = base.index["baidu:\(id)"]!
                return BaiduDirectoryRefresh.Metadata(id: id, path: item.path, modified: item.modifiedDate!)
            }
        }
        #expect(confirmResult.visitedDirectories == ["/root/a", "/root/c"])
        #expect(Set(confirmResult.pendingDirectories) == ["/root", "/root/a/b"])
        #expect(confirmResult.snapshot["baidu:4"] == nil)
        #expect(confirmResult.snapshot["baidu:5"]?.songIDs == ["old"])

        // Works cleanly even when >24h have elapsed since the previous scan.
        let lateState = BaiduSnapshotResumeState(
            baselineScanEpoch: 1,
            roots: ["/root"],
            createdAt: now.addingTimeInterval(48 * 3600)
        )
        let lateResult = try await BaiduDirectoryRefresh.prepare(lateState, baseline: base) { ids in
            ids.map { id in
                let item = base.index["baidu:\(id)"]!
                return BaiduDirectoryRefresh.Metadata(id: id, path: item.path, modified: item.modifiedDate!)
            }
        }
        #expect(lateResult.visitedDirectories == ["/root/a", "/root/a/b", "/root/c"])

        // Deleting a parent folder and its child folder (/root/a + /root/a/b) must not enqueue vanished /root/a.
        let nestedDeletedResult = try await BaiduDirectoryRefresh.prepare(state, baseline: base) { ids in
            ids.filter { $0 == 3 }.map { id in
                let item = base.index["baidu:\(id)"]!
                return BaiduDirectoryRefresh.Metadata(id: id, path: item.path, modified: item.modifiedDate!)
            }
        }
        #expect(nestedDeletedResult.visitedDirectories == ["/root/c"])
        #expect(Set(nestedDeletedResult.pendingDirectories) == ["/root"])
        #expect(!nestedDeletedResult.liveDirectories.contains("/root/a"))
    }
}
