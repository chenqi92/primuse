import Foundation

/// filemetas 的时间只描述直接子项。每个已知目录都要独立核对，不能用祖先的时间替代。
public enum BaiduDirectoryRefresh {
    public struct Metadata: Equatable, Sendable {
        public let id: Int64
        public let path: String
        public let modified: Date

        public init(id: Int64, path: String, modified: Date) {
            self.id = id
            self.path = path
            self.modified = modified
        }

        public init?(row: [String: Any]) {
            func number(_ key: String) -> Int64? {
                if let value = row[key] as? String { return Int64(value) }
                return (row[key] as? NSNumber)?.int64Value
            }
            guard let id = number("fs_id"), id > 0, let path = row["path"] as? String, path.hasPrefix("/"),
                  number("isdir") == 1, let time = number("server_mtime"), time > 0 else { return nil }
            self.init(id: id, path: path, modified: Date(timeIntervalSince1970: Double(time)))
        }
    }

    public static let batchSize = 80
    private static let startedKey = "baiduFolderCheckStart"

    public static func marker(start: Date) -> [String: String] {
        [BaiduSnapshotIdentity.cursorKey: BaiduSnapshotIdentity.cursorVersion,
         startedKey: String(start.timeIntervalSince1970)]
    }

    /// 父目录来自本地时仍要向服务端核对每个子目录，不能沿用父列表里的旧时间。
    public static func checkChildren(
        _ expected: [Int64: String],
        lookup: @Sendable ([Int64]) async throws -> [Metadata]
    ) async throws -> [String: Metadata]? {
        let ids = expected.keys.sorted()
        var result = [String: Metadata]()
        for start in stride(from: 0, to: ids.count, by: batchSize) {
            try Task.checkCancellation()
            let batch = Array(ids[start..<min(start + batchSize, ids.count)])
            let rows = try await lookup(batch)
            let requested = Set(batch)
            guard rows.count == batch.count else { return nil }
            for row in rows {
                guard requested.contains(row.id), expected[row.id] == row.path, row.modified.timeIntervalSince1970 > 0,
                      result.updateValue(row, forKey: row.path) == nil else { return nil }
            }
        }
        return result
    }

    /// 先收齐所有批次，再把已核实的目录写入原有的可恢复快照。
    /// 单个目录被删除、重命名或移动时只把相关父目录与新位置标脏并入队重列，不再整批作废退回全树扫描；
    /// 若存在重复/错乱应答或非预期结构，仍保守退回原始队列。
    public static func prepare(
        _ initial: BaiduSnapshotResumeState, baseline: SourceSyncState,
        lookup: @Sendable ([Int64]) async throws -> [Metadata]
    ) async throws -> BaiduSnapshotResumeState {
        guard !baseline.requiresDeepScan, !baseline.indexBaselineLost,
              baseline.pendingDirectories.isEmpty,
              baseline.reconciliation == nil
                || baseline.reconciliation?.kind == .baiduIdentityAndDeletionConfirmation,
              baseline.scanEpoch % 16 != 0,
              baseline.cursors[BaiduSnapshotIdentity.cursorKey] == BaiduSnapshotIdentity.cursorVersion,
              let raw = baseline.cursors[startedKey], let start = Double(raw),
              initial.createdAt.timeIntervalSince1970 >= start,
              initial.snapshot.isEmpty, initial.visitedDirectories.isEmpty else { return initial }
        let roots = Set(initial.roots)
        var verified = Set<String>()
        var changed = [String: Date]()
        var dirtyDirectories = Set<String>()
        var vanishedSubtreePrefixes = Set<String>()
        var batch = [Int64: SourceSyncIndexedItem]()

        func isInsideSelectedRoots(_ path: String) -> Bool {
            initial.roots.contains { $0 == "/" || path == $0 || path.hasPrefix($0 + "/") }
        }

        func verify(_ items: [Int64: SourceSyncIndexedItem]) async throws -> Bool {
            try Task.checkCancellation()
            let results = try await lookup(items.keys.sorted())
            var seen = Set<Int64>()
            var returnedByID = [Int64: Metadata]()
            for row in results {
                guard items[row.id] != nil, seen.insert(row.id).inserted else { return false }
                returnedByID[row.id] = row
            }
            for (id, item) in items {
                guard let row = returnedByID[id] else {
                    // 目录已被删或移出：不要整批放弃，重列其父目录并放弃缓存该子树。
                    if let parent = item.parentPath { dirtyDirectories.insert(parent) }
                    vanishedSubtreePrefixes.insert(item.path)
                    continue
                }
                if row.path != item.path {
                    // 目录被移动或重命名：重列旧父目录、新父目录（若在范围内）与新路径本身。
                    if let parent = item.parentPath { dirtyDirectories.insert(parent) }
                    vanishedSubtreePrefixes.insert(item.path)
                    if isInsideSelectedRoots(row.path) {
                        let newParent = (row.path as NSString).deletingLastPathComponent
                        if isInsideSelectedRoots(newParent) { dirtyDirectories.insert(newParent) }
                        dirtyDirectories.insert(row.path)
                    }
                    continue
                }
                guard !verified.contains(row.path), changed[row.path] == nil else { return false }
                if item.modifiedDate == row.modified && row.modified.timeIntervalSince1970 < start - 2 {
                    verified.insert(row.path)
                } else {
                    changed[row.path] = row.modified
                }
            }
            return true
        }
        for item in baseline.index.directoryItems {
            guard let id = BaiduSnapshotIdentity.fsID(from: item.stableKey), id > 0,
                  let parent = item.parentPath, item.path.hasPrefix("/"),
                  initial.roots.contains(where: { $0 == "/" || item.path.hasPrefix($0 + "/") }),
                  (item.path as NSString).deletingLastPathComponent == parent,
                  batch.updateValue(item, forKey: id) == nil else { return initial }
            if batch.count == batchSize {
                guard try await verify(batch) else { return initial }
                batch.removeAll(keepingCapacity: true)
            }
        }
        if !batch.isEmpty, try await !verify(batch) { return initial }

        // 待确认删除的条目所在父目录必须权威重列，其余未变目录照常复用。
        for key in baseline.missingStableKeys.keys {
            if let item = baseline.index[key], let parent = item.parentPath {
                dirtyDirectories.insert(parent)
            } else {
                return initial
            }
        }

        // 已删除/移动目录的任何后代目录也绝不复用缓存，且不把已消失的旧路径重新入队列举。
        func isInVanishedSubtree(_ path: String) -> Bool {
            vanishedSubtreePrefixes.contains { prefix in
                path == prefix || path.hasPrefix(prefix + "/")
            }
        }
        if !vanishedSubtreePrefixes.isEmpty {
            verified = verified.filter { !isInVanishedSubtree($0) }
            changed = changed.filter { path, _ in !isInVanishedSubtree(path) }
            dirtyDirectories = dirtyDirectories.filter { !isInVanishedSubtree($0) }
        }
        verified.subtract(dirtyDirectories)
        guard !verified.isEmpty else { return initial }

        let pending = Set(initial.pendingDirectories)
        var seeded = initial
        seeded.visitedDirectories = verified
        seeded.liveDirectories.formUnion(verified)
        seeded.liveDirectories.formUnion(changed.keys)
        let extraPending = Set(changed.keys).union(dirtyDirectories).filter {
            !verified.contains($0) && !pending.contains($0) && isInsideSelectedRoots($0)
        }
        seeded.liveDirectories.formUnion(extraPending)
        seeded.pendingDirectories.append(contentsOf: extraPending.sorted())
        // 根和变化/脏目录仍然取真实列表。只从原快照带回已核实目录的直属条目，保留曲目身份和附属文件指纹。
        for (key, previous) in baseline.index {
            try Task.checkCancellation()
            guard let parent = previous.parentPath,
                  BaiduSnapshotIdentity.fsID(from: key) != nil else { return initial }
            let inVanishedSubtree = vanishedSubtreePrefixes.contains { prefix in
                parent == prefix || parent.hasPrefix(prefix + "/")
                    || previous.path == prefix || previous.path.hasPrefix(prefix + "/")
            }
            if !inVanishedSubtree {
                guard roots.contains(parent) || seeded.liveDirectories.contains(parent) else { return initial }
            }
            guard verified.contains(parent), !inVanishedSubtree else { continue }
            var current = previous
            if previous.isDirectory, let date = changed[previous.path] { current.modifiedDate = date }
            current.seenEpoch = baseline.scanEpoch + 1
            seeded.snapshot[key] = current
        }
        return seeded
    }
}
