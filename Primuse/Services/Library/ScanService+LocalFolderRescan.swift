import Darwin
import Foundation
import PrimuseKit

/// 重扫一个本地文件夹之后，没看到的歌删不删。用的是整源扫描、Apple TV 同一套证词（`ServerCatalogDeletionConfirmationPolicy`）：
/// 少一两首照旧马上删；一首都没看到，或者文件夹空了、上面挂着的是另一块磁盘而少了一半以上，先留着并在源卡片上说明，
/// 再扫一次仍然不在才删。一次少了一大批的多等一票。
enum LocalFolderRescanPolicy {
    static func removalPlan(
        missing: Set<String>,
        priorCount: Int,
        listedNothing: Bool,
        rootsLookUnmounted: Bool,
        previousMissingCounts: [String: Int]
    ) -> ServerCatalogDeletionConfirmationPolicy.Plan {
        ServerCatalogDeletionConfirmationPolicy.plan(
            missing: missing,
            existingCount: priorCount,
            listedNothing: listedNothing || (rootsLookUnmounted && missing.count * 2 >= priorCount),
            previousMissingCounts: previousMissingCounts,
            previousEvidenceRevision: nil,
            currentRevision: nil,
            authority: .authoritative
        )
    }

    /// 磁盘拔掉以后，它的挂载点可能还在，只是一个空文件夹；挂载点上换了一块磁盘时，看到的是别的内容。
    static func looksUnmounted(_ url: URL) -> Bool {
        var folder = Darwin.stat(), parent = Darwin.stat()
        guard stat(url.path, &folder) == 0 else { return true }
        guard (folder.st_mode & S_IFMT) == S_IFDIR else { return false }
        let isMountPoint = stat(url.deletingLastPathComponent().path, &parent) == 0 && parent.st_dev != folder.st_dev
        return isMountPoint || hasNoEntries(atPath: url.path)
    }

    private static func hasNoEntries(atPath path: String) -> Bool {
        guard let directory = opendir(path) else { return true }
        defer { closedir(directory) }
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if ![".", "..", ".DS_Store"].contains(name) { return false }
        }
        return true
    }
}

/// 重扫一个本地文件夹的结果。
struct LocalFolderRescan: Sendable {
    // crash-pattern: allow library-array-property 只有这个文件夹里变了的歌，提交后即放掉
    var upserts: [Song]
    // crash-pattern: allow song-id-collection-property 只有这个文件夹里确认没了的歌，提交后即放掉
    var removedIDs: Set<String>
    var index: SourceSyncIndex
    /// 还没确认就先留着的歌各缺席了几次：这个文件夹里的按这一轮，别处的照旧。
    var missingCounts: [String: Int]
    /// 还在等确认的歌，源卡片据此说明。
    // crash-pattern: allow song-id-collection-property 只有等确认的歌
    var heldIDs: [String]

    /// 记进同步状态：下一次重扫或完整扫描接着数，源卡片说明为什么还留着。
    func recordHeldSongs(in state: inout SourceSyncState) {
        state.missingCatalogSongIDs = missingCounts
        state.reconciliation = heldIDs.isEmpty ? nil : SourceSyncReconciliation(
            kind: .serverCatalogMassDisappearance, unresolvedStableKeys: heldIDs, detectedAt: Date()
        )
    }
}

extension ScanService {
    @concurrent
    nonisolated static func scanLocalSubtree(
        _ local: LocalFileSource, roots: Set<String>, existingCatalog: ScanExistingSongsFromCatalog, state: SourceSyncState, epoch: Int64, scanStartedAt: Date
    ) async throws -> LocalFolderRescan {
        func isInScope(_ path: String) -> Bool {
            roots.contains { SourceDirectorySelectionPolicy.covers($0, path, for: .local) }
        }
        try await local.connect()
        let orderedRoots = roots.sorted()
        var mounts: [(url: URL, snapshot: VolumeMountSnapshot)] = []
        for root in orderedRoots {
            for url in try await local.scanStartURLs(for: root) { mounts.append((url, try VolumeMountSnapshot(capturing: url))) }
        }
        var priorScopedIDs: Set<String> = []
        for pos in existingCatalog.start.ids.indices where existingCatalog.start.isLibraryRow(at: pos) {
            if isInScope(existingCatalog.start.paths[pos]) {
                priorScopedIDs.insert(existingCatalog.start.ids[pos])
            }
        }
        var pictures = SourceScanWalkLog()
        var visited: [Song] = []
        var visitedIDs: Set<String> = []
        var upserts: [Song] = []
        for root in orderedRoots {
            let listing = try await local.scanListing(from: root, existingCatalog: existingCatalog, scanStartedAt: scanStartedAt)
            try listing.pictures.recordImages(in: &pictures, epoch: epoch)
            for try await row in listing.songs {
                try Task.checkCancellation()
                var song = row.song
                guard isInScope(song.filePath) else { continue }
                let fileExtension = (song.filePath as NSString).pathExtension
                if row.titleMetadataInspected, !song.isCueTrack, song.fileFormat != .flac,
                   let url = try? await local.localURL(for: song.filePath),
                   let slices = await BoundedLocalTagSliceReader.readSlices(
                       from: url, fileExtension: fileExtension.isEmpty ? song.fileFormat.rawValue : fileExtension
                   ),
                   let parsed = EmbeddedTagMetadataParser.parse(
                       head: slices.head, tail: slices.tail, fileExtension: fileExtension.isEmpty ? song.fileFormat.rawValue : fileExtension
                   ) {
                    song.comment = song.comment ?? parsed.comment; song.mood = song.mood ?? parsed.mood
                    song.language = song.language ?? parsed.language; song.composer = song.composer ?? parsed.composer
                    song.lyricist = song.lyricist ?? parsed.lyricist
                    song.bpm = song.bpm ?? parsed.bpm
                }
                let old = priorScopedIDs.contains(song.id) ? existingCatalog.startSong(song.id) : nil
                if let old {
                    song.contentMetadata = SongContentMetadata.merging(previous: old.contentMetadata, incoming: song.contentMetadata)
                    song = SongUserMetadataPolicy.preservingUserEdits(from: old, in: song)
                    song.dateAdded = old.dateAdded
                }
                visited.append(song); visitedIDs.insert(song.id)
                if old != song { upserts.append(song) }
            }
        }
        // 扫到一半磁盘换了、没了：看到的不是同一个文件夹，这一轮什么都不算。
        for mount in mounts { try mount.snapshot.verifyUnchanged(reportedPath: mount.url.path) }

        let plan = LocalFolderRescanPolicy.removalPlan(
            missing: priorScopedIDs.subtracting(visitedIDs),
            priorCount: priorScopedIDs.count,
            listedNothing: visitedIDs.isEmpty,
            rootsLookUnmounted: mounts.contains { LocalFolderRescanPolicy.looksUnmounted($0.url) },
            previousMissingCounts: state.missingCatalogSongIDs
        )
        if plan.hasPendingConfirmations {
            plog("⏸ Local folder rescan keeps \(plan.pendingSongIDs.count) of \(priorScopedIDs.count) song(s) it did not find until another scan confirms (mass=\(plan.isMassDisappearance))")
        }
        let held = plan.pendingSongIDs.compactMap { existingCatalog.startSong($0) }
        try existingCatalog.checkFailure()

        func reindexing(_ base: SourceSyncState, epoch: Int64, songs: [Song]) -> SourceSyncState {
            var base = base
            base.scanEpoch = epoch
            return restoringLegacyPathIndex(
                base: base, sourceID: state.sourceID, scopeFingerprint: state.scopeFingerprint,
                identityScopeFingerprint: state.identityScopeFingerprint ?? state.scopeFingerprint,
                songs: songs, directories: orderedRoots
            ) ?? base
        }
        var rebuilt = state
        for entry in state.index.values where isInScope(entry.path) && !(entry.isDirectory && roots.contains(entry.path)) {
            rebuilt.index[entry.stableKey] = nil
        }
        for (key, picture) in pictures { rebuilt.index[key] = picture }
        // 先留着的歌还在原来的文件夹里显示，但不算这一轮看到的。
        if !held.isEmpty { rebuilt = reindexing(rebuilt, epoch: state.scanEpoch, songs: held) }
        rebuilt = reindexing(rebuilt, epoch: epoch, songs: visited)

        let stillHeldElsewhere = state.reconciliation?.kind == .serverCatalogMassDisappearance
            ? state.reconciliation?.unresolvedStableKeys.filter { !priorScopedIDs.contains($0) } ?? [] : []
        return LocalFolderRescan(
            upserts: upserts, removedIDs: plan.confirmedDeletionSongIDs, index: rebuilt.index,
            missingCounts: state.missingCatalogSongIDs.filter { !priorScopedIDs.contains($0.key) }
                .merging(plan.missingCounts.filter { plan.pendingSongIDs.contains($0.key) }) { $1 },
            heldIDs: stillHeldElsewhere + plan.pendingSongIDs
        )
    }
}
