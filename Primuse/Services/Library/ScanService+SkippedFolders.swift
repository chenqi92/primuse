import Foundation
import PrimuseKit

extension ScanService.ScanState {
    /// 扫完了，有要说一句的（流量不够没读的分轨、读不出来跳过的文件夹、服务器不肯给的分轨表）就返回挂上提示的状态；没有答 nil。
    @MainActor
    func notingFinishedScan(of scanner: ConnectorScanner, source: MusicSource) async -> Self? {
        let skippedFolders = await scanner.skippedUnreadableDirectoryCount
        let quotaDeferredReads = await scanner.downloadQuotaExhausted
        let refusedSheets = await scanner.refusedSheetCount
        guard skippedFolders > 0 || quotaDeferredReads || refusedSheets > 0 else { return nil }
        var state = self
        if quotaDeferredReads {
            plog("📂 \(source.name): scan finished; file reads deferred until the download quota recovers")
            state = state.notingDeferredDownloadQuotaReads(service: source.type.displayName)
        }
        if skippedFolders > 0 {
            plog("📂 \(source.name): scan finished with \(skippedFolders) unreadable folder(s) skipped")
            state = state.notingSkippedUnreadableFolders(skippedFolders)
        }
        if refusedSheets > 0 {
            plog("📂 \(source.name): scan finished; the server would not hand over \(refusedSheets) CUE sheet(s) or disc image(s)")
            state = state.notingRefusedSheets(refusedSheets)
        }
        return state
    }

    /// 扫完了，但网盘下载流量不足（见 `ScanSourceWideFailurePolicy`）：文件列表照常收录、已有的歌都在，
    /// 要读文件内容才能拆的分轨（CUE、整盘镜像）这次没拆。这要用户去补流量，源卡片上说清楚。
    func notingDeferredDownloadQuotaReads(service: String) -> Self {
        guard reconciliationMessage == nil else { return self }
        var state = self
        state.reconciliationMessage = String(format: String(localized: "scan_download_quota_deferred_reads_format"), service)
        return state
    }

    /// 扫完了，但有几个子文件夹读不出来、跳过了（见 `ScanUnreadableDirectoryPolicy`）：源卡片上说一句。
    /// 卡片上已经挂着别的提示（等确认删除、重读标签的结果）时不盖掉它。
    func notingSkippedUnreadableFolders(_ count: Int) -> Self {
        guard count > 0, reconciliationMessage == nil else { return self }
        var state = self
        state.reconciliationMessage = String(format: String(localized: "scan_skipped_unreadable_folders_format"), count)
        return state
    }

    /// 扫完了，但有几个 .cue 或光盘镜像服务器不肯给内容（多半是这个账号没有读权限）：新的整轨因此没拆成单曲，不说的话用户只看到
    /// 一首很长的歌。权限不会自己好，源卡片上说一句该去看哪里。
    func notingRefusedSheets(_ count: Int) -> Self {
        guard count > 0, reconciliationMessage == nil else { return self }
        var state = self
        state.reconciliationMessage = String(format: String(localized: "scan_refused_cue_sheets_format"), count)
        return state
    }
}

extension ScanService {
    /// 扫完以后把要说的一句挂到源卡片上（见 `notingFinishedScan`）。
    func noteFinishedScan(of scanner: ConnectorScanner, source: MusicSource, generation: Int) async {
        guard let noted = await (scanStates[source.id] ?? ScanState()).notingFinishedScan(of: scanner, source: source),
              isCurrentScan(source.id, generation: generation) else { return }
        scanStates[source.id] = noted
    }

    /// 单独重扫的文件夹要入库了：先放回这个源停着的整源扫描里（见 `SourceScanResumeState.relist`）。那次扫描还没走出一步的不用管，
    /// 续扫时本来就全部要列。
    func relistInPausedScan(_ folders: Set<String>, sourceID: String) {
        guard var checkpoint = checkpoints[sourceID], checkpoint.phase == .scanning,
              var progress = checkpoint.directoryState, progress.relist(folders) else { return }
        checkpoint.directoryState = progress
        checkpoints[sourceID] = checkpoint
        persistCheckpoints(force: true)
    }

    /// 单独重扫已经入库：把它列到的并进这个源停着的整源扫描（见 `SourceScanResumeState.absorb`），续扫时这些文件夹不用再列一遍。
    /// 单独重扫的是扫描目录本身、停着的那次差的也就是这些时，续扫只剩收尾。`listed`、`epoch` 是这一次列过的文件夹和轮次。
    func foldIntoPausedScan(
        _ rescanned: SourceSyncIndex, listed: Set<String>, roots: Set<String>, epoch: Int64, source: MusicSource
    ) async {
        guard let paused = checkpoints[source.id], paused.phase == .scanning,
              let progress = paused.directoryState, progress.isUsable else { return }
        let type = source.type
        let selected = paused.resolvedDirectories ?? paused.directories
        let unpublished = Set(paused.songs.map(\.id))
        let (folded, outdated) = await Task.detached(priority: .utility) {
            func isInside(_ path: String) -> Bool {
                listed.contains(SourceSyncSubtreePolicy.scanDirectory(path, sourceType: type))
                    || roots.contains { SourceDirectorySelectionPolicy.covers($0, path, for: type) }
            }
            var state = progress
            let outdated = state.absorb(
                rescanned, epoch: epoch, coversEverything: selected.allSatisfy(isInside), unpublished: unpublished, isInside: isInside
            )
            return (state, outdated)
        }.value
        // 合并的时候用户可能清掉了这次扫描、改了扫描目录。
        guard var current = checkpoints[source.id], current.directoryState == progress else { return }
        current.directoryState = folded
        current.songs.removeAll { outdated.contains($0.id) }
        checkpoints[source.id] = current
        persistCheckpoints(force: true)
        plog("📂 Folder rescan: \(listed.count) folder(s) counted as listed in the paused scan, \(folded.pendingDirectories.count) left")
    }

    /// Audiobookshelf 扫完了,但有书服务端给不出内容、跳过了:源卡片上说是哪几本。没扫完的不说,卡片上有别的话要讲。
    func noteBooksLeftUnread(by source: MusicSource, generation: Int) {
        guard source.type == .audiobookshelf, isCurrentScan(source.id, generation: generation) else { return }
        let state = scanStates[source.id] ?? ScanState()
        guard !state.isScanning, !state.hasPendingWork, state.failureMessage == nil else { return }
        let books = AudiobookshelfUnreadBooks(sourceID: source.id).books
        guard let first = books.first else { return }
        plog("📚 \(source.name): scan finished; \(books.count) unreadable item(s) skipped")
        scanStates[source.id] = state.notingUnreadableBooks(first: first.title, count: books.count)
    }
}

extension ScanService.ScanState {
    func notingUnreadableBooks(first title: String, count: Int) -> Self {
        guard count > 0, reconciliationMessage == nil else { return self }
        var state = self
        state.reconciliationMessage = count == 1
            ? String(format: String(localized: "scan_skipped_unreadable_book_format"), title)
            : String(format: String(localized: "scan_skipped_unreadable_books_format"), title, count)
        return state
    }
}
