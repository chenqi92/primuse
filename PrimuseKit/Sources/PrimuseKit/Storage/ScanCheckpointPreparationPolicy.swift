import Foundation

public enum ScanCheckpointPreparationPolicy {
    /// Use the last checkpoint write to measure the pause so a scan can keep making progress for days.
    public static func localImportDate(startingAt start: Date, resuming batch: Date?, lastCheckpointAt: Date?) -> Date {
        if let batch, let lastCheckpointAt, start.timeIntervalSince(lastCheckpointAt) < 24 * 60 * 60 {
            return ServerSongCatalogMergePolicy.normalizedAddedDate(batch)
        }
        return ServerSongCatalogMergePolicy.normalizedAddedDate(start)
    }

    /// Preserves real progress for the same directory scope. Otherwise creates
    /// a restartable intent whose root queue is known before network I/O.
    public static func preparingCheckpoint(
        existing: ScanCheckpoint?,
        directories: [String],
        mode: SourceSyncMode,
        scopeFingerprint: String? = nil,
        localImportDate: Date? = nil,
        priorAutomaticResumeFailureCount: Int = 0,
        now: Date = Date()
    ) -> ScanCheckpoint {
        if var existing,
           existing.isUsable,
           existing.directories == directories,
           scopeFingerprint == nil || existing.scopeFingerprint == scopeFingerprint {
            if let localImportDate {
                let batch = Self.localImportDate(startingAt: localImportDate, resuming: existing.localImportDate,
                                                 lastCheckpointAt: existing.updatedAt)
                if batch != existing.localImportDate {
                    existing.localImportDate = batch
                    existing.updatedAt = now
                }
            }
            return existing
        }

        let intent: ScanCheckpointIntent
        switch mode {
        case .automatic:
            intent = .automatic
        case .quick:
            intent = .quickOnly
        case .deep:
            intent = .fullScan
        }
        return ScanCheckpoint(
            phase: .initial,
            intent: intent,
            directories: directories,
            songs: [],
            totalCount: 0,
            currentFile: "",
            updatedAt: now,
            localImportDate: localImportDate.map(ServerSongCatalogMergePolicy.normalizedAddedDate),
            scopeFingerprint: scopeFingerprint,
            directoryState: SourceScanResumeState(pendingDirectories: directories),
            automaticResumeFailureCount: max(0, priorAutomaticResumeFailureCount)
        )
    }
}

public extension SourceScanResumeState {
    /// 整源扫描停在半路时，用户又单独重扫了几个文件夹：重扫入库之前先把它们放回待列的队列。进度里记的还是重扫之前的样子，
    /// 入库以后没来得及并进重扫的结果（见 `absorb`）就退出的话，续扫收尾时会把重扫刚找到的歌当成服务器上已经没有的删掉。
    /// 进度没有变就答 false。
    mutating func relist(_ folders: Set<String>) -> Bool {
        guard isUsable else { return false }
        let added = folders.subtracting(pendingDirectories).sorted()
        guard !added.isEmpty else { return false }
        pendingDirectories += added
        return true
    }

    /// 单独重扫已经入库：把它列到的条目和歌并进停着的进度，列过的文件夹不用再列。`rescanned` 是重扫之后的整份索引，`epoch` 是
    /// 这一次重扫记在条目上的轮次，`isInside` 答一个文件夹在不在这一次重扫的范围里。`coversEverything`：重扫已经把选中的
    /// 目录整个列了一遍，原来的进度用不上了，续扫只剩收尾。
    /// 答 `unpublished`（停着的那次读到、断点里还带着的歌）里哪些已经过时：重扫又读过它们所在的文件夹，续扫收尾时再交一遍会
    /// 把重扫的结果盖回去。
    mutating func absorb(
        _ rescanned: SourceSyncIndex, epoch: Int64, coversEverything: Bool, unpublished: Set<String> = [],
        isInside: (String) -> Bool
    ) -> Set<String> {
        guard isUsable else { return [] }
        // 同一个文件夹里的条目挨在一起，问过的不再问。
        var lastParent: (path: String, isInside: Bool)?
        func isUnderRescannedFolder(_ item: SourceSyncIndexedItem) -> Bool {
            if item.isDirectory, isInside(item.path) { return true }
            guard let parent = item.parentPath else { return false }
            if let lastParent, lastParent.path == parent { return lastParent.isInside }
            let answer = isInside(parent)
            lastParent = (parent, answer)
            return answer
        }
        var outdated = coversEverything ? unpublished : []
        var log = SourceScanWalkLog()
        if !coversEverything {
            log = walkLog
            if !unpublished.isEmpty {
                for (_, item) in log where !item.songIDs.isEmpty && isUnderRescannedFolder(item) {
                    outdated.formUnion(item.songIDs.filter(unpublished.contains))
                }
            }
        }
        for (key, item) in rescanned where item.seenEpoch == epoch || isUnderRescannedFolder(item) {
            log.updateValue(item, forKey: key)
            log.insertSongIDs(item.songIDs)
            outdated.formUnion(item.songIDs.filter(unpublished.contains))
        }
        // 重写过的键一个个记着，断点每存一次都要写出来；重扫的是一大片时并成一段，不留这份清单。
        if log.shadowedKeys.count > SourceScanWalkLog.maximumPendingRows { log.consolidate() }
        walkLog = log
        pendingDirectories = coversEverything ? [] : pendingDirectories.filter { !isInside($0) }
        return outdated
    }

    /// 电视的续扫跳过条目里记着「走完了」的文件夹，光放回队列不够：这个文件夹和它下面的都改回没走完，
    /// 记在里面的文件跟着作废，续扫时重新列。已经走完、没有东西要续的不动。
    mutating func reopenAndRelist(_ folder: String) -> Bool {
        guard isUsable, !pendingDirectories.isEmpty else { return false }
        var entries = index
        var reopened = false
        for (key, item) in entries where item.isDirectory && item.seenEpoch > 0
            && (item.path == folder || TVFolderRescanPolicy.contains(filePath: item.path, inDirectory: folder)) {
            entries[key]?.seenEpoch = 0
            reopened = true
        }
        if reopened { index = entries }
        return relist([folder]) || reopened
    }

    /// 电视上单独重扫走完、入库以后，把它列到的换进停着的进度：这个文件夹和它下面的算走完了，续扫时不用再列。
    /// 停着的只差这些时，留它自己这一层待列：电视把没有待列文件夹的断点当成扫完了的，续扫再列这一层就能收尾，下面的不用再走。
    mutating func absorb(_ rescanned: SourceScanResumeState, folder: String) -> Bool {
        guard isUsable, rescanned.isUsable, !pendingDirectories.isEmpty else { return false }
        func isInside(_ path: String) -> Bool {
            path == folder || TVFolderRescanPolicy.contains(filePath: path, inDirectory: folder)
        }
        let remaining = pendingDirectories.filter { !isInside($0) }
        // 文件夹自己那一条留着原来的（名字和上级是列它的上级时记的），下面的都以重扫列到的为准。
        var entries = index.filter { $0.value.path == folder || !isInside($0.value.path) }
        let isKnown = entries.values.contains { $0.isDirectory && $0.path == folder }
        for (key, item) in rescanned.index where isInside(item.path) && (item.path != folder || !isKnown) { entries[key] = item }
        for (key, item) in entries where item.isDirectory && item.path == folder {
            entries[key]?.seenEpoch = remaining.isEmpty ? 0 : 1
        }
        var songIDs = encounteredSongIDs
        for item in entries.values { songIDs.formUnion(item.songIDs) }
        index = entries
        encounteredSongIDs = songIDs
        pendingDirectories = remaining.isEmpty ? [folder] : remaining
        return true
    }
}
