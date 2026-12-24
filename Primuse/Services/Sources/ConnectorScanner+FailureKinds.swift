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

    /// 一张 .cue、一个光盘镜像没读出来，是不是只当成「这个文件这一轮没读到」：它的分轨沿用曲库里的，文件夹里别的照常扫。
    /// 下载流量用完，或者问题只在这一个文件上（文件没了、没有读权限、别的程序占着、只读回来一截）都算。断网、限流、
    /// 令牌失效照旧往上抛，由文件夹那一层处理。
    nonisolated static func leavesSheetUnread(_ error: Error, path: String, sourceType: MusicSourceType?) -> Bool {
        if stopsRemoteReads(error) { return true }
        guard concernsOnlyOneFile(error, sourceType: sourceType) else { return false }
        plog("⚠️ CUE sheet id=\(RemoteLocationFingerprint.key(path)) could not be read this time; its known tracks stay (\(type(of: error)))")
        return true
    }

    /// 文件夹刚刚才列成功，所以 SMB 读文件时答的「登录被拒」「连接失败」说的是这个文件：没有权限、被占用、打不开它都这么答，
    /// 断了线、超时另有说法。登录真的失效时，下一次列文件夹会再遇到，照旧停下。别的协议答这两样说的就是登录和连接本身
    /// （FTP 断了线也是「连接失败」），留给文件夹那一层。
    nonisolated static func concernsOnlyOneFile(_ error: Error, sourceType: MusicSourceType?) -> Bool {
        guard !Task.isCancelled, !OperationCancellationPolicy.isCancellation(error),
              !ScanDirectoryFailureKind.isNetworkFailure(error) else { return false }
        if error is CueSheetTruncatedRead || isMissingPathError(error) || ScanDirectoryFailureKind.isUnreadable(error) { return true }
        if let failure = error as? HTTPResponseFailure { return failure.statusCode == 404 || failure.statusCode == 410 }
        // WebDAV 服务器自己答的「不让读」「没有」；跳到别处才被拒的可能是下载地址过期，不算。
        if let answer = error as? RemoteMetadataHTTPStatusError { return !answer.followedRedirect && [403, 404, 410].contains(answer.statusCode) }
        switch error {
        case SourceError.authenticationFailed, SourceError.connectionFailed: return sourceType == .smb
        case CloudDriveError.permissionDenied(.fileRead): return true
        default: return MetadataWriteFailurePolicy.denial(error) != nil
        }
    }

    /// 服务器不肯给这个文件，扫完要告诉用户去看读取权限。只读回来一截的下一次多半就好了，流量用完另有一句话，都不算。
    nonisolated static func wasRefused(_ error: Error) -> Bool {
        !(error is CueSheetTruncatedRead) && !stopsRemoteReads(error)
    }

    /// 要的区间比文件长、整个请求被拒，或者应答对不上这个区间：WebDAV 后面接着网盘的下载节点时会这样。没这个文件、没登录、
    /// 太频繁不算，按列表里的大小再要一次也一样。
    nonisolated static func refusesReadPastEnd(_ error: Error) -> Bool {
        if case MetadataRangeReadError.invalidRangeResponse = error { return true }
        guard let status = (error as? RemoteMetadataHTTPStatusError)?.statusCode else { return false }
        return (400..<500).contains(status) && ![401, 404, 410, 429].contains(status)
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
