import Foundation
import PrimuseKit

/// 兼容只传游标的调用方。和可恢复扫描共用一次目录验证和同一套移动、附属文件差分。
extension BaiduPanSource: IncrementalMusicSourceConnector {
    func initialChangeCursors(for roots: [String]) async throws -> [String: String] {
        try await initialSnapshotMarker(for: roots)
    }

    func changes(
        since cursors: [String: String],
        roots: [String],
        index: SourceSyncIndex
    ) async throws -> IncrementalSourceChanges {
        guard cursors[BaiduSnapshotIdentity.cursorKey] == BaiduSnapshotIdentity.cursorVersion else {
            return IncrementalSourceChanges(cursors: cursors, requiresDeepScan: true)
        }
        let pass = Int64(cursors["baiduFolderPass"] ?? "") ?? 1
        let epoch = (1...16).contains(pass) ? pass : 16
        let state = SourceSyncState(sourceID: sourceID, scopeFingerprint: "", cursors: cursors,
                                    index: index, scanEpoch: epoch)
        var result = try await snapshotChanges(from: state, roots: roots, rootIdentities: [], resumeState: nil,
                                               budget: .uninterruptedReconciliation) { _, _ in }
        result.cursors["baiduFolderPass"] = String(epoch % 16 + 1)
        // 此接口无法传回上一次待确认的缺失记录，交给常规扫描确认。
        if result.missingStableKeys?.isEmpty == false { result.requiresDeepScan = true }
        return result
    }

    func directoryMetadata(_ ids: [Int64], budget: BaiduSnapshotBudgetTracker? = nil) async throws -> [BaiduDirectoryRefresh.Metadata] {
        guard !ids.isEmpty, ids.count <= BaiduDirectoryRefresh.batchSize, ids.allSatisfy({ $0 > 0 }) else {
            throw CloudDriveError.invalidResponse
        }
        let json = try await callAPI(
            base: "https://pan.baidu.com/rest/2.0/xpan/multimedia",
            queryItems: [.init(name: "method", value: "filemetas"),
                         .init(name: "fsids", value: "[" + ids.map(String.init).joined(separator: ",") + "]")],
            snapshotBudget: budget
        )
        guard let rows = json["list"] as? [[String: Any]], rows.count <= ids.count else {
            throw CloudDriveError.invalidResponse
        }
        return try rows.map { row in
            guard let value = BaiduDirectoryRefresh.Metadata(row: row) else { throw CloudDriveError.invalidResponse }
            return value
        }
    }

    func verifiedSnapshot(_ start: BaiduSnapshotResumeState, state: SourceSyncState,
                          tracker: BaiduSnapshotBudgetTracker) async throws -> BaiduSnapshotResumeState {
        do {
            return try await BaiduDirectoryRefresh.prepare(start, baseline: state) { ids in
                try await self.directoryMetadata(ids, budget: tracker)
            }
        } catch CloudDriveError.invalidResponse, CloudDriveError.fileNotFound, CloudDriveError.apiError {
            try Task.checkCancellation()
            return start
        }
    }
}
