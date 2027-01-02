import Foundation
import PrimuseKit

/// 批量删歌的编排。三种语义共用一条提交路径：
///
/// - `.libraryOnly` 只丢库记录（会写 tombstone，重扫不会再回来，且经快照同步
///   传播到其他设备），实体文件原样留在源上；
/// - `.deviceLocal` 只在本机隐藏，账本留着完整歌曲记录，可以在来源页原样恢复。
///   源端没有删除能力（Subsonic 系、UPnP 等）或删除被拒时走这条；
/// - `.sourceFiles` 先删源端文件，且**只有**确实删掉（或本就不存在）的那些
///   才允许从库里移除并 tombstone。删失败的必须留在库中 —— 否则它们会被
///   tombstone 永久挡住重扫，而用户没有恢复入口。这条安全约定与
///   `DuplicateCleanupService` 一致。删除被永久性拒绝（403/405/只读挂载）的
///   那些会作为 `locallyRemovableSongs` 交回界面，由用户决定是否改走
///   `.deviceLocal`。
@MainActor
@Observable
final class SongBatchRemovalService {
    /// nil 表示空闲。
    private(set) var progress: Progress?
    private(set) var lastOutcome: Outcome?
    /// 每完成一次批量删除递增。界面监听它弹结果提示，而不是监听进度的 100% ——
    /// 那一刻资料库事务尚未提交。
    private(set) var completionRevision: UInt = 0

    private let library: MusicLibrary
    private let sourceManager: SourceManager
    private let sourcesStore: SourcesStore
    private let player: AudioPlayerService

    private var activeTask: Task<Void, Never>?
    /// 删源文件时等曲库目录可用的上限(测试可将其调短)。
    @ObservationIgnored var songModelTimeout: Duration = .seconds(60)
    /// 由界面在发起 `.deviceLocal` 跟进时带上的原因与服务端报错原文。
    private var pendingLocalRemovalReason: SongLocalRemovalReason?
    private var pendingLocalRemovalDetails: [String: String] = [:]

    init(
        library: MusicLibrary,
        sourceManager: SourceManager,
        sourcesStore: SourcesStore,
        player: AudioPlayerService
    ) {
        self.library = library
        self.sourceManager = sourceManager
        self.sourcesStore = sourcesStore
        self.player = player
    }
}

extension SongBatchRemovalService {
    enum Mode: Equatable, Sendable {
        case libraryOnly
        case deviceLocal
        case sourceFiles
    }

    struct Progress: Equatable {
        let done: Int
        let total: Int
        let mode: Mode
        var isFinished: Bool { done >= total }
    }

    struct Outcome: Equatable {
        let mode: Mode
        /// 真正从库里移除的数量。
        let removed: Int
        /// 源端删除失败、因而保留在库中的数量。
        let failed: Int
        /// 调用方在发起前就排除掉的数量（源类型不支持删除等）。
        let skipped: Int
        /// 删除被源端永久拒绝、可以改为「仅从本机移除」的歌。
        // crash-pattern: allow library-array-property songs in a single user batch deletion refused by a read-only source
        var locallyRemovableSongs: [Song] = []
        /// 上面这些歌对应的服务端报错原文。
        var locallyRemovableDetails: [String: String] = [:]
        /// 源端没删掉时报的第一条原文。只删一首又没删掉时，结果提示里带上它。
        var failureMessage: String?

        var offersLocalRemoval: Bool { !locallyRemovableSongs.isEmpty }
    }

    var isBusy: Bool { activeTask != nil }

    /// 已有任务进行中时忽略再次触发。调用方不需要 await，只关心 `progress`
    /// 和 `completionRevision`。
    @discardableResult
    func remove(
        _ songs: [Song],
        mode: Mode,
        skipped: Int = 0,
        localRemovalReason: SongLocalRemovalReason? = nil,
        localRemovalDetails: [String: String] = [:]
    ) -> Task<Void, Never>? {
        guard activeTask == nil, !songs.isEmpty else { return nil }
        guard mode != .libraryOnly || !songs.contains(where: SourceFileDeletionPolicy.isFileSegment) else { return nil }
        pendingLocalRemovalReason = localRemovalReason
        pendingLocalRemovalDetails = localRemovalDetails
        progress = Progress(done: 0, total: songs.count, mode: mode)

        let task = Task { @MainActor in
            defer {
                // 让界面看到 100% 再清状态，跟结果提示错开。
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))
                    if self.progress?.isFinished == true {
                        self.progress = nil
                    }
                }
                self.activeTask = nil
            }

            switch mode {
            case .libraryOnly, .deviceLocal:
                await self.player.prepareQueueForRemovingSongs(withIDs: Set(songs.map(\.id)))
                self.commit(removable: songs, failed: [], mode: mode, skipped: skipped)
            case .sourceFiles:
                let usable = await self.library.whenUsable(timeout: self.songModelTimeout)
                if usable, let reader = await self.library.catalogReaderCaughtUp() {
                    await self.deleteSourceFiles(songs, skipped: skipped, reader: reader)
                } else {
                    self.refuseSourceDeletion(songs, skipped: skipped)
                }
            }
            let total = self.progress?.total ?? songs.count
            self.progress = Progress(done: total, total: total, mode: mode)
        }
        activeTask = task
        return task
    }

    /// 按源类型把待删列表分成「能删源文件」和「只能留着」两拨，让确认弹窗
    /// 能提前把数字摊给用户看，而不是删完才说有几首没删掉。
    /// 仅歌单的歌（`collectionOnlySongIDs`）和音乐服务器里的 CUE 分轨背后没有能单独删的文件，归到「只能留着」。
    nonisolated static func partitionForSourceDeletion(
        _ songs: [Song],
        sourceTypesByID: [String: MusicSourceType],
        readOnlySourceIDs: Set<String> = [],
        collectionOnlySongIDs: Set<String> = []
    ) -> (deletable: [Song], skipped: [Song]) {
        var deletable: [Song] = []
        var skipped: [Song] = []
        for song in songs {
            if SourceFileDeletionPolicy.canDeleteSourceFile(
                of: song,
                sourceType: sourceTypesByID[song.sourceID],
                isReadOnly: readOnlySourceIDs.contains(song.sourceID),
                isCollectionOnly: collectionOnlySongIDs.contains(song.id)
            ) {
                deletable.append(song)
            } else {
                skipped.append(song)
            }
        }
        return (deletable, skipped)
    }

    private func deleteSourceFiles(_ requested: [Song], skipped: Int, reader: LibraryCatalogReader) async {
        let types = Dictionary(sourcesStore.allSources.map { ($0.id, $0.type) }, uniquingKeysWith: { first, _ in first })
        let readOnly = Set(sourcesStore.allSources.lazy.filter(\.isReadOnly).map(\.id))
        let eligible = Self.partitionForSourceDeletion(
            requested, sourceTypesByID: types, readOnlySourceIDs: readOnly,
            collectionOnlySongIDs: CollectionOnlySongStore.shared.songIDs
        )
        let skipped = skipped + eligible.skipped.count
        typealias FileKey = SourceFileDeletionPolicy.FileKey
        let selected = Dictionary(grouping: eligible.deletable, by: FileKey.init)
        var seen = Set<FileKey>()
        let files = eligible.deletable.filter { seen.insert(FileKey($0)).inserted }
        let includesSegments = eligible.deletable.contains(where: SourceFileDeletionPolicy.isFileSegment)
        guard let (folderSnapshot, respelled) = try? await Self.folderSiblings(of: eligible.deletable, reader: reader) else {
            refuseSourceDeletion(requested, skipped: skipped)
            return
        }
        let hidden = Array(library.deviceLocalExcludedSongsByID.values)
        let affected = includesSegments
            ? SourceFileDeletionPolicy.affectedSongs(deleting: eligible.deletable, in: folderSnapshot + respelled + hidden)
            : eligible.deletable
        let tracksByFile = Dictionary(grouping: affected, by: FileKey.init)
        let deletingIDs = Set(affected.map(\.id))
        if let current = player.currentSong, let playingFile = tracksByFile[FileKey(current)] {
            await player.prepareQueueForRemovingSongs(withIDs: Set(playingFile.map(\.id)))
        }
        progress = Progress(done: 0, total: files.count, mode: .sourceFiles)
        let sidecarDeletionSongIDs: Set<String>
        if includesSegments {
            sidecarDeletionSongIDs = []
        } else {
            sidecarDeletionSongIDs = await Task.detached(priority: .utility) {
                let retained = (folderSnapshot + respelled).filter { !deletingIDs.contains($0.id) } + hidden
                return SourceManager.sidecarDeletionSongIDs(deleting: files, retaining: retained)
            }.value
        }

        var lastPublishAt = Date.distantPast
        let outcomes = await sourceManager.deleteSourceFiles(
            for: files,
            deleteSidecarsForSongIDs: sidecarDeletionSongIDs
        ) { done in
            let now = Date()
            guard done == files.count
                    || done.isMultiple(of: 16)
                    || now.timeIntervalSince(lastPublishAt) >= 0.1
            else { return }
            self.progress = Progress(
                done: min(done, max(files.count - 1, 0)),
                total: files.count, mode: .sourceFiles
            )
            lastPublishAt = now
        }

        var removable: [Song] = []
        var failed: [Song] = []
        var locallyRemovable: [Song] = []
        var locallyRemovableDetails: [String: String] = [:]
        var failureMessage: String?
        for outcome in outcomes {
            let key = FileKey(outcome.song)
            if outcome.result.shouldRemoveLibraryRecord {
                removable.append(contentsOf: tracksByFile[key] ?? [outcome.song])
                continue
            }
            let selectedTracks = selected[key] ?? [outcome.song]
            failed.append(contentsOf: selectedTracks)
            let message = outcome.result.failedPaths.first?.message ?? ""
            if failureMessage == nil, !message.isEmpty { failureMessage = message }
            guard SongLocalRemovalPolicy.canResolveLocally(
                failureReasons: Set(outcome.result.failedPaths.map(\.reason))
            ) else { continue }
            locallyRemovable.append(contentsOf: selectedTracks)
            if !message.isEmpty {
                for track in selectedTracks { locallyRemovableDetails[track.id] = message }
            }
        }

        if includesSegments, !removable.isEmpty,
           let latestReader = await library.catalogReaderCaughtUp(),
           let (latestSiblings, respelled) = try? await Self.folderSiblings(of: removable, reader: latestReader) {
            let catalogue = latestSiblings + respelled + library.locallyRemovedEntries().map(\.song)
            removable = SourceFileDeletionPolicy.affectedSongs(deleting: removable, in: catalogue)
            let removedIDs = Set(removable.map(\.id))
            // 本来就没有的那些照旧出库，但旁边的歌词、封面留着；和它们共用的也留着。
            let deletedFiles = SourceManager.splitByConfirmedDeletion(files, outcomes: outcomes).deleted
            let deletedKeys = Set(deletedFiles.map(FileKey.init))
            let retainedSongs = catalogue.filter { !removedIDs.contains($0.id) || !deletedKeys.contains(FileKey($0)) }
            let sourceManager = self.sourceManager
            Task { @MainActor in
                await sourceManager.deleteSidecars(for: deletedFiles, retaining: retainedSongs)
            }
        }
        await player.prepareQueueForRemovingSongs(withIDs: Set(removable.map(\.id)))
        commit(
            removable: removable,
            failed: failed,
            mode: .sourceFiles,
            skipped: skipped,
            locallyRemovableSongs: locallyRemovable,
            locallyRemovableDetails: locallyRemovableDetails,
            failureMessage: failureMessage
        )
    }

    /// 不同写法的目录可能共用歌词，也可能包含同一文件的分轨；仅 FileKey 完全相同的分轨一起移除。
    private nonisolated static func folderSiblings(
        of songs: [Song],
        reader: LibraryCatalogReader
    ) async throws -> (songs: [Song], respelled: [Song]) {
        var foldersBySource: [String: Set<String>] = [:]
        for song in songs {
            if !song.filePath.isEmpty {
                foldersBySource[song.sourceID, default: []].insert((song.filePath as NSString).deletingLastPathComponent)
            }
            if let cue = song.cueSheetPath, !cue.isEmpty {
                foldersBySource[song.sourceID, default: []].insert((cue as NSString).deletingLastPathComponent)
            }
        }
        let pairs = foldersBySource
        return try await reader.read { catalog in
            var seen = Set<String>()
            var siblings: [Song] = []
            for (sourceID, folders) in pairs {
                for folder in folders {
                    let rowids = try catalog.rowList(sourceID: sourceID, directory: folder, recursive: false).rowids
                    for start in stride(from: 0, to: rowids.count, by: 512) {
                        let slice = Array(rowids[start..<min(start + 512, rowids.count)])
                        for song in try catalog.songs(rowids: slice) where seen.insert(song.id).inserted {
                            siblings.append(song)
                        }
                    }
                }
            }
            return (siblings, try catalog.songsInRespelledFolders(pairs))
        }
    }

    private func commit(
        removable: [Song],
        failed: [Song],
        mode: Mode,
        skipped: Int,
        locallyRemovableSongs: [Song] = [],
        locallyRemovableDetails: [String: String] = [:],
        failureMessage: String? = nil
    ) {
        var removedCount = removable.count
        if !removable.isEmpty {
            switch mode {
            case .deviceLocal:
                removedCount = removeFromThisDeviceOnly(removable)
            case .libraryOnly, .sourceFiles:
                // `.sourceFiles` 只把确认删掉了的行交到这里, 所以墓碑日后可以
                // 在同一路径换了文件时让路; `.libraryOnly` 的源文件是故意留着
                // 的 —— 弹窗承诺过重新扫描不会把它们加回来, 墓碑永不撤销。
                let remainingCounts = library.deleteSongs(
                    removable,
                    sourceFileDeleted: mode == .sourceFiles
                )
                for (sourceID, remaining) in remainingCounts {
                    sourcesStore.updateLocal(sourceID) { $0.songCount = remaining }
                }
            }
        }
        if !failed.isEmpty {
            plog("⚠️ Batch removal kept \(failed.count) songs in library (source deletion failed)")
        }
        lastOutcome = Outcome(
            mode: mode,
            removed: removedCount,
            failed: failed.count + removable.count - removedCount,
            skipped: skipped,
            locallyRemovableSongs: locallyRemovableSongs,
            locallyRemovableDetails: locallyRemovableDetails,
            failureMessage: failureMessage
        )
        completionRevision &+= 1
    }

    /// 一批里可能混着「源端本来就不支持删除」和「用户主动保留远端文件」两种
    /// 语义，账本要如实记录，所以按原因分组提交。
    private func removeFromThisDeviceOnly(_ songs: [Song]) -> Int {
        let sourcesByID = Dictionary(
            sourcesStore.allSources.map { ($0.id, $0) },
            uniquingKeysWith: { current, _ in current }
        )
        let explicitReason = pendingLocalRemovalReason
        let grouped = Dictionary(grouping: songs) { song in
            let source = sourcesByID[song.sourceID]
            return explicitReason ?? SongLocalRemovalPolicy.reasonWithoutRemoteDeletion(
                for: source?.type,
                isReadOnly: source?.isReadOnly == true
            )
        }
        var removed = 0
        for (reason, group) in grouped {
            do {
                let remainingCounts = try library.removeSongsFromThisDevice(
                    group,
                    reason: reason,
                    detailsBySongID: pendingLocalRemovalDetails
                )
                removed += group.count
                for (sourceID, remaining) in remainingCounts {
                    sourcesStore.updateLocal(sourceID) { $0.songCount = remaining }
                }
            } catch {
                plog("⚠️ Device-local removal failed for \(group.count) song(s): \(error.localizedDescription)")
            }
        }
        pendingLocalRemovalReason = nil
        pendingLocalRemovalDetails = [:]
        return removed
    }

}

extension SongBatchRemovalService {
    /// 曲库答不了(歌曲模型装不回来):一个文件都不删,选中的歌按删除失败交回(结果提示里是「N 首删除失败」)。
    private func refuseSourceDeletion(_ requested: [Song], skipped: Int) {
        let types = Dictionary(sourcesStore.allSources.map { ($0.id, $0.type) }, uniquingKeysWith: { first, _ in first })
        let readOnly = Set(sourcesStore.allSources.lazy.filter(\.isReadOnly).map(\.id))
        let eligible = Self.partitionForSourceDeletion(
            requested, sourceTypesByID: types, readOnlySourceIDs: readOnly,
            collectionOnlySongIDs: CollectionOnlySongStore.shared.songIDs
        )
        plog("⚠️ Batch removal deleted nothing: the song model did not come back (\(eligible.deletable.count) songs kept)")
        commit(removable: [], failed: eligible.deletable, mode: .sourceFiles, skipped: skipped + eligible.skipped.count)
    }
}
