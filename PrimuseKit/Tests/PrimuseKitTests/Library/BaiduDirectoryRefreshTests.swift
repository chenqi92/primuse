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

    @Test func failureNeverSeedsAPartialSnapshot() async throws {
        let state = BaiduSnapshotResumeState(baselineScanEpoch: 1, roots: ["/root"], createdAt: now)
        let base = baseline()
        for outcome in ["missing", "moved", "duplicate"] {
            let result = try await BaiduDirectoryRefresh.prepare(state, baseline: base) { ids in
                var rows = ids.map { id in
                    let item = base.index["baidu:\(id)"]!
                    return BaiduDirectoryRefresh.Metadata(id: id, path: item.path, modified: item.modifiedDate!)
                }
                if outcome == "missing" { rows.removeLast() }
                if outcome == "moved" { rows[1] = .init(id: 2, path: "/other", modified: now) }
                if outcome == "duplicate" { rows[1] = rows[0] }
                return rows
            }
            #expect(result == state)
        }
        var pending = base
        pending.missingStableKeys = ["baidu:4": 1]
        let result = try await BaiduDirectoryRefresh.prepare(state, baseline: pending) { _ in
            Issue.record("Missing entries require a fresh listing")
            return []
        }
        #expect(result == state)
    }
}
