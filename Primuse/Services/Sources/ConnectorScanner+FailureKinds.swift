import Foundation
import PrimuseKit

extension ConnectorScanner {
    /// 看着像绕回上级的文件夹（见 `ScanDirectoryLoopPolicy`）不再往下走：同一批文件不会换个路径再进一遍曲库。
    nonisolated static func skipsLoopingDirectory(_ path: String) -> Bool {
        guard ScanDirectoryLoopPolicy.looksLikeLoop(path) else { return false }
        plog("↷ Skipped a folder that loops back into the scanned tree [\(RemoteLocationFingerprint.describe(path))]")
        return true
    }

    /// 扫描遇到的错误是不是整个源都一样（见 `ScanSourceWideFailurePolicy`）；只关这个文件夹、这个文件的答 nil。
    /// 单个文件夹没有读权限已经由各协议换成 `RemoteLocationUnreadableError`，不在这里。
    nonisolated static func sourceWideFailure(_ error: Error) -> ScanSourceWideFailure? {
        if let failure = error as? HTTPResponseFailure {
            if failure.isRateLimitFailure { return .rateLimited }
            return failure.statusCode == 401 ? .signInRejected : nil
        }
        if let status = error as? RemoteDirectoryHTTPStatusError { return status.isRateLimited ? .rateLimited : nil }
        if error is SourceConnectionTerminalError { return .signInRejected }
        switch error {
        case SourceError.authenticationFailed, SynologyError.notLoggedIn, CloudDriveError.notAuthenticated,
             CloudDriveError.tokenExpired, CloudDriveError.tokenRefreshFailed:
            return .signInRejected
        case SourceError.credentialUnavailable, CloudDriveError.credentialTemporarilyUnavailable,
             CloudDriveError.credentialReadFailed:
            return .credentialUnavailable
        case CloudDriveError.permissionDenied(.accountAccess): return .accountAccessDenied
        case CloudDriveError.rateLimited: return .rateLimited
        case CloudDriveError.downloadQuotaExceeded: return .downloadQuotaExhausted
        case CloudDriveError.apiError(let code, _):
            return code == 401 ? .signInRejected : code == 429 ? .rateLimited : nil
        default: return nil
        }
    }

    /// 列一个文件夹失败之后要不要停下整次走查。
    nonisolated static func stopsWalk(_ error: Error) -> ScanSourceWideFailure? {
        guard let failure = sourceWideFailure(error),
              ScanSourceWideFailurePolicy.action(for: failure, during: .listing) == .stopWalk else { return nil }
        return failure
    }

    /// 网络一时不通没列出来的文件夹挪到待列队列的最前（走查从队尾取，等于这一轮最后再列一次），答 true 时还不算失败。
    /// 第二次仍不行才记成没列到，由续扫接着做（见 `ScanDirectoryRetryLedger`）。
    nonisolated static func listsAgainLater(
        _ directory: String, after error: Error, _ retries: inout ScanDirectoryRetryLedger, _ pending: inout [String]
    ) -> Bool {
        guard retries.postpones(directory, isNetworkFailure: ScanDirectoryFailureKind.isNetworkFailure(error)) else { return false }
        pending.insert(directory, at: 0)
        plog("↻ Folder listing hit a network failure; listing it once more at the end of this walk [\(RemoteLocationFingerprint.describe(directory))]: \(error.localizedDescription)")
        return true
    }

    /// 读文件内容失败之后，这一轮剩下的读文件内容的请求还发不发。
    nonisolated static func stopsRemoteReads(_ error: Error) -> Bool {
        ScanSourceWideFailurePolicy.action(for: sourceWideFailure(error), during: .fileRead) == .stopRemoteReads
    }

    nonisolated static func isMissingPathError(_ error: Error) -> Bool {
        ScanDirectoryFailureKind.isMissingPath(error)
    }

    /// 系统文件夹（见 `ScanSystemFolderPolicy`）不列、不往下走，答 true；以前扫进来、落在里面的歌照旧留着。
    /// `holding` 记着哪些系统文件夹里有歌：第一次遇到系统文件夹时才把整个源看一遍（多半一个也没有），之后每个只查它。
    nonisolated static func skipsSystemFolder<Index: SourceSyncIndexReading>(
        _ folder: RemoteFileItem,
        holding: inout Set<String>?,
        baseline: Index,
        existing: ScanExistingSongs,
        in walk: inout SourceScanWalkLog
    ) -> Bool {
        guard ScanSystemFolderPolicy.skips(folderName: folder.name) else { return false }
        let folders = holding ?? systemFoldersHoldingSongs(existing)
        holding = folders
        if folders.contains(folder.path.lowercased()) {
            plog("↷ Kept songs under a skipped system folder [\(RemoteLocationFingerprint.describe(folder.path))]")
            keepIndexedSubtree(of: folder.path, baseline: baseline, existing: existing, in: &walk)
        }
        return true
    }

    /// 这一轮没往下走的子文件夹（读不了、扫描中途没了、系统文件夹）：它下面已经在曲库里的照旧算这一轮见到的，
    /// 留在扫描结果里。没列出来不足以说明那些歌没了；之后哪次列到上级、或者有变动通知，再按实情对上。
    nonisolated static func keepIndexedSubtree<Index: SourceSyncIndexReading>(
        of directory: String,
        baseline: Index,
        existing: ScanExistingSongs,
        in walk: inout SourceScanWalkLog
    ) {
        for (key, entry) in indexedSubtree(rootedAt: directory, in: baseline) {
            walk.updateValue(entry, forKey: key)
            walk.insertSongIDs(entry.songIDs)
        }
        // 源改过、老的曲库里身份索引可能是空的或不全，这些行同样要保住。
        let ids = existing.songIDs(under: directory) { immediateChildPath(descendant: $0, of: directory) != nil }
        for id in ids { walk.insertSongID(id) }
    }

    /// 以前扫进曲库的歌落在哪些系统文件夹里（路径转小写）。
    private nonisolated static func systemFoldersHoldingSongs(_ existing: ScanExistingSongs) -> Set<String> {
        var folders: Set<String> = []
        existing.forEachStartPath { path in
            for folder in ScanSystemFolderPolicy.enclosingSystemFolders(ofPath: path) { folders.insert(folder.lowercased()) }
        }
        return folders
    }

    /// `rootPath` 这个目录本身与它之下的所有条目。先只沿目录条目一层层找出子树里的
    /// 目录路径,再扫一遍收下父目录落在其中的条目——与反复整份扫描直到不再变化的结果相同。
    private nonisolated static func indexedSubtree<Index: SourceSyncIndexReading>(
        rootedAt rootPath: String,
        in index: Index
    ) -> [String: SourceSyncIndexedItem] {
        var knownPaths: Set<String> = [rootPath]
        var directories: [SourceSyncIndexedItem] = []
        index.forEachDirectoryItem { directories.append($0) }
        var madeProgress = true
        while madeProgress {
            madeProgress = false
            for entry in directories where !knownPaths.contains(entry.path) {
                guard entry.path == rootPath
                        || entry.parentPath.map(knownPaths.contains) == true else { continue }
                knownPaths.insert(entry.path)
                madeProgress = true
            }
        }
        var result: [String: SourceSyncIndexedItem] = [:]
        for (key, entry) in index
        where entry.path == rootPath || entry.parentPath.map(knownPaths.contains) == true {
            result[key] = entry
        }
        return result
    }

    private nonisolated static func immediateChildPath(
        descendant: String,
        of directory: String
    ) -> String? {
        var base = directory
        while base.count > 1, base.hasSuffix("/") {
            base.removeLast()
        }
        if base.isEmpty { base = "/" }
        let prefix = base == "/" ? "/" : "\(base)/"
        let candidate = descendant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard candidate.count > prefix.count,
              candidate.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
        let suffix = candidate.dropFirst(prefix.count)
        guard let component = suffix.split(separator: "/", omittingEmptySubsequences: true).first else {
            return nil
        }
        return prefix + component
    }
}
