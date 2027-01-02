import Foundation
import PrimuseKit

extension ConnectorScanner {
    /// 扫描索引和曲库可能来自不同一次提交。路径型索引里的 ID 已经指向别处时，
    /// 既不能拿它覆盖新位置，也不能在清理旧目录时删掉那首歌。
    func canReuseIndexedID(_ id: String, for entry: SourceSyncIndexedItem, existing: ScanExistingSongs) -> Bool {
        guard existing.contains(id) else { return false }
        guard entry.stableKey.hasPrefix("path:"), !(connector is any StableProviderSongIdentityConnector)
        else { return true }
        return existing.originalFilePath(forID: id) == entry.path
    }

    func preferredSongID(
        for item: RemoteFileItem, entry: SourceSyncIndexedItem?, existing: ScanExistingSongs,
        siblings: SidecarHintResolver.DirectoryIndex
    ) -> String? {
        // 旧索引可能合并过同名文件，甚至只记得已经删除的那首。优先按路径字节取回 ID，
        // 列表里另有只差写法的文件时不借用对方的 ID。单个文件仍允许服务端改变写法。
        if !(connector is any StableProviderSongIdentityConnector) {
            if let id = existing.songID(forExactPath: item.path) { return id }
            if siblings.hasTwin(ofFileNamed: item.name) { return nil }
        }
        if let entry, entry.songIDs.count == 1, let id = entry.songIDs.first,
           canReuseIndexedID(id, for: entry, existing: existing), let song = existing[id], !song.isCueTrack {
            return id
        }
        return existing.songID(forOriginalPath: item.path)
    }

    /// 这个文件在扫描索引里的键:服务器给了编号就用编号;同目录里有只差写法的文件时各用各的。
    func indexKey(for item: RemoteFileItem, siblings: SidecarHintResolver.DirectoryIndex? = nil) -> String {
        item.providerID ?? (siblings?.hasTwin(ofFileNamed: item.name) == true
            ? SourceSyncPathKey.distinct(item.path) : SourceSyncPathKey.plain(item.path))
    }

    /// 上一份索引里记着这个文件的键。老索引把只差写法的两个文件记在平常的键下,没有各自的就还认那一条。
    func storedIndexKey(
        for item: RemoteFileItem, siblings: SidecarHintResolver.DirectoryIndex, in index: some SourceSyncIndexReading
    ) -> String {
        let key = indexKey(for: item, siblings: siblings)
        return item.providerID != nil || index.item(forKey: key) != nil ? key : SourceSyncPathKey.plain(item.path)
    }

    /// 曲库里只差写法的几首中,这次没列出来的。老索引只记了其中一个,照旧条目清理清不掉另一首。
    /// 在认领列出来的文件之前算:服务器换了写法的那首随后会被认领回来。
    func unlistedTwinSongIDs(
        in directory: String, listed siblings: [RemoteFileItem], existing: ScanExistingSongs
    ) -> [String] {
        guard !(connector is any StableProviderSongIdentityConnector) else { return [] }
        let twins = existing.twinSongs(in: directory)
        guard !twins.isEmpty else { return [] }
        let listed = Set(siblings.map { Array($0.path.utf8) })
        return twins.filter { song in
            !listed.contains(Array(song.filePath.utf8))
                && existing[song.id]?.filePath.utf8.elementsEqual(song.filePath.utf8) == true
        }.map(\.id)
    }

    private struct FileMatch: Hashable {
        let name: String
        let rawName: Data
        let size: Int64
        let modified: Int64?
        let revision: String?

        init?(_ item: SourceSyncIndexedItem) {
            guard !item.isDirectory, item.size > 0, !item.songIDs.isEmpty,
                  item.path.hasPrefix("/"),
                  item.stableKey == SourceSyncPathKey.plain(item.path) || item.stableKey == SourceSyncPathKey.distinct(item.path),
                  let version = CueSheetScanCache.FileVersion(
                    size: item.size, modifiedDate: item.modifiedDate, revision: item.revision
                  ) else { return nil }
            name = item.displayName ?? (item.path as NSString).lastPathComponent
            rawName = Data(name.utf8)
            size = version.size
            modified = version.modifiedMilliseconds
            revision = version.revision
        }
    }

    /// 只扫目标目录时，未走到旧目录不说明旧文件消失了。先找一一对应的新增文件，
    /// 再单独核实原位置。旁边的文件即使不在列表里也不参与本轮增删。
    func reconcileFolderMoves(
        upserts: inout [String: Song], index: inout SourceSyncIndex, existing: ScanExistingSongsFromCatalog,
        removedIDs: Set<String>, sourceType: MusicSourceType, selectedRoots: [String], epoch: Int64
    ) async throws {
        guard sourceType.itemPathsCarryFileNames, !(connector is any StableProviderSongIdentityConnector),
              !existing.start.isEmpty, !upserts.isEmpty else { return }
        var destinations: [FileMatch: SourceSyncIndexedItem] = [:]
        var ambiguous = Set<FileMatch>()
        for song in upserts.values where !existing.start.contains(song.id) {
            guard let item = index[SourceSyncPathKey.distinct(song.filePath)] ?? index[SourceSyncPathKey.plain(song.filePath)],
                  item.seenEpoch == epoch,
                  item.songIDs.first == song.id, let match = FileMatch(item),
                  item.songIDs.allSatisfy({ upserts[$0] != nil && !existing.start.contains($0) }) else { continue }
            if destinations.updateValue(item, forKey: match) != nil { ambiguous.insert(match) }
            // 大批导入留给整源扫描，不能把一次目录扫描变成额外的整源网络走查。
            if destinations.count > 1024 { return }
        }
        guard !destinations.isEmpty else { return }
        let originals = try originalFiles(
            matching: destinations, existing: existing, index: index, epoch: epoch, ambiguous: &ambiguous
        )
        var byParent: [String: [FileMatch]] = [:]
        for (match, original) in originals where !ambiguous.contains(match) {
            guard let parent = original.parentPath, let target = destinations[match],
                  original.songIDs.count == target.songIDs.count, original.songIDs.count <= 256,
                  original.songIDs.allSatisfy({ id in
                      guard let pos = existing.start.position(of: id) else { return false }
                      return existing.start.isLibraryRow(at: pos) && existing.start.paths[pos].utf8.elementsEqual(original.path.utf8)
                          && !removedIDs.contains(id) && upserts[id] == nil
                  }) else { continue }
            byParent[parent, default: []].append(match)
        }
        var remainingListings = 16
        for parent in byParent.keys.sorted() {
            guard remainingListings > 0, let matches = byParent[parent] else { break }
            let paths = Set(matches.compactMap { originals[$0]?.path })
            let absent = try await confirmedMissing(
                paths, in: parent, selectedRoots: selectedRoots, remaining: &remainingListings
            )
            for match in matches {
                guard let old = originals[match], absent.contains(old.path), var target = destinations[match] else { continue }
                let previous = Dictionary(grouping: old.songIDs.compactMap(existing.startSong), by: \.cueStartTime)
                let pairs = target.songIDs.compactMap { newID -> (String, Song)? in
                    guard let incoming = upserts[newID], incoming.filePath.utf8.elementsEqual(target.path.utf8),
                          let matches = previous[incoming.cueStartTime], matches.count == 1,
                          let stored = matches.first, stored.filePath.utf8.elementsEqual(old.path.utf8),
                          let moved = movedSong(stored, to: incoming, from: parent) else { return nil }
                    return (newID, moved)
                }
                try existing.checkFailure()
                guard pairs.count == old.songIDs.count, Set(pairs.map { $0.1.id }).count == pairs.count else { continue }
                for (newID, moved) in pairs {
                    upserts[newID] = nil
                    upserts[moved.id] = moved
                }
                target.songIDs = pairs.map { $0.1.id }
                index[old.stableKey] = nil
                index[target.stableKey] = target
            }
        }
    }

    /// 升级后目录索引可能只重建了新位置。用扫描起步时的路径找候选，只有同名且索引缺失
    /// 才点读旧行。常见的 01.flac 可能有几万份，超出上限就不推断移动。
    private func originalFiles(
        matching targets: [FileMatch: SourceSyncIndexedItem], existing: ScanExistingSongsFromCatalog,
        index: SourceSyncIndex, epoch: Int64, ambiguous: inout Set<FileMatch>
    ) throws -> [FileMatch: SourceSyncIndexedItem] {
        let names = Set(targets.keys.map { $0.name[...] })
        let start = existing.start
        var idsByPath: [Data: [String]] = [:]
        var count = 0
        for i in start.paths.indices {
            if i.isMultiple(of: 1024) { try Task.checkCancellation() }
            let path = start.paths[i]
            guard let slash = path.lastIndex(of: "/"), names.contains(path[path.index(after: slash)...]) else { continue }
            count += 1
            if count > LibraryScale.maxMaterializedRows { return [:] }
            idsByPath[Data(path.utf8), default: []].append(start.ids[i])
        }
        var originals: [FileMatch: SourceSyncIndexedItem] = [:]
        for (bytes, ids) in idsByPath {
            let path = String(decoding: bytes, as: UTF8.self)
            let twinKey = SourceSyncPathKey.distinct(path)
            let key = index.contains(key: twinKey) ? twinKey : SourceSyncPathKey.plain(path)
            let item: SourceSyncIndexedItem
            if let indexed = index[key] {
                guard indexed.seenEpoch != epoch, indexed.path.utf8.elementsEqual(path.utf8), Set(indexed.songIDs) == Set(ids) else { continue }
                item = indexed
            } else {
                guard let id = ids.first, let row = existing.startSong(id) else { continue }
                item = SourceSyncIndexedItem(
                    stableKey: key, path: path, parentPath: (path as NSString).deletingLastPathComponent,
                    isDirectory: false, songIDs: ids, size: row.fileSize, modifiedDate: row.lastModified, revision: row.revision
                )
            }
            guard let match = FileMatch(item), targets[match] != nil else { continue }
            if originals.updateValue(item, forKey: match) != nil { ambiguous.insert(match) }
        }
        try existing.checkFailure()
        return originals
    }

    /// 整个文件夹被挪走时，404 也可能来自权限或挂载异常。只有上级列表也确认该目录消失才认领。
    private func confirmedMissing(
        _ paths: Set<String>, in parent: String, selectedRoots: [String], remaining: inout Int
    ) async throws -> Set<String> {
        var directory = parent
        var expected = paths
        while remaining > 0,
              SourceSyncSubtreePolicy.scopedPathRoots(directory, selectedRoots: selectedRoots) == [directory] {
            try Task.checkCancellation()
            remaining -= 1
            do {
                var missing = expected
                func subtract(_ items: [RemoteFileItem]) {
                    let names = Set(missing.map { ($0 as NSString).lastPathComponent.lowercased() })
                    var found = Set<String>()
                    for item in items {
                        let name = item.name.lowercased()
                        if names.contains(name) { found.insert(name) }
                    }
                    missing = missing.filter { !found.contains(($0 as NSString).lastPathComponent.lowercased()) }
                }
                if let confirming = connector as? any DestructiveDirectoryListingConfirmingConnector,
                   confirming.requiresDestructiveDirectoryListingConfirmation {
                    subtract(try await confirming.listFiles(at: directory, confirmingPreviouslyObservedPaths: expected))
                } else {
                    subtract(try await connector.listFiles(at: directory))
                    if !missing.isEmpty { subtract(try await connector.listFiles(at: directory)) }
                }
                try Task.checkCancellation()
                return directory == parent ? missing : (missing.isEmpty ? [] : paths)
            } catch {
                if OperationCancellationPolicy.isCancellation(error) { throw CancellationError() }
                if Self.stopsWalk(error) != nil { remaining = 0 }
                guard Self.isMissingPathError(error), directory != "/" else { return [] }
                expected = [directory]
                directory = (directory as NSString).deletingLastPathComponent
            }
        }
        return []
    }

    private func movedSong(_ stored: Song, to incoming: Song, from parent: String) -> Song? {
        guard stored.fileSize == incoming.fileSize, stored.isCueTrack == incoming.isCueTrack,
              !ServerSongCatalogMergePolicy.modificationTimeChanged(existing: stored.lastModified, incoming: incoming.lastModified),
              stored.revision == nil || incoming.revision == nil || stored.revision == incoming.revision,
              !stored.isDiscImageTrack, !incoming.isDiscImageTrack,
              !PrimuseConstants.supportedStreamDescriptorExtensions.contains(
                (incoming.filePath as NSString).pathExtension.lowercased()
              ) else { return nil }
        if stored.isCueTrack {
            guard let oldSheet = stored.cueSheetPath, let newSheet = incoming.cueSheetPath,
                  (oldSheet as NSString).lastPathComponent == (newSheet as NSString).lastPathComponent,
                  stored.trackNumber == incoming.trackNumber, stored.cueStartTime == incoming.cueStartTime,
                  stored.cueEndTime == incoming.cueEndTime else { return nil }
        }
        func reference(_ old: String?, _ new: String?) -> String? {
            SourceSidecarReferencePolicy.reconciledReference(
                existing: old, incoming: new, currentParentPath: parent, authoritative: true
            )
        }
        var song = stored
        song.filePath = incoming.filePath
        song.cueSheetPath = incoming.cueSheetPath
        if stored.isCueTrack {
            if !CueTrackRescanPolicy.keepsStoredRow(existing: song, rebuilt: incoming) {
                song = CueTrackRescanPolicy.replacement(existing: song, rebuilt: incoming)
                song.id = stored.id
            }
            song.adoptCueSheetReplayGain(from: incoming)
        }
        song.lastModified = incoming.lastModified
        song.revision = incoming.revision
        if !SourceImageCoverPrecedencePolicy.keepsEmbeddedCover(of: song, over: incoming.coverArtFileName) {
            song.coverArtFileName = reference(stored.coverArtFileName, incoming.coverArtFileName)
        }
        song.lyricsFileName = reference(stored.lyricsFileName, incoming.lyricsFileName)
        song.mvPath = reference(stored.referencedMusicVideoPath, incoming.referencedMusicVideoPath)
        return SongUserMetadataPolicy.preservingUserEdits(from: stored, in: song)
    }

    /// 一份 .cue 的原文：没变过的用上次留下的，要重新下载的读全了才算（见 `CueSheetScanCache.wholeSheet`）。
    func cueSheetData(for item: RemoteFileItem) async throws -> Data {
        let version = CueSheetScanCache.FileVersion(size: item.size, modifiedDate: item.modifiedDate, revision: item.revision)
        let readsPastEnd = sourceType?.clipsReadsPastFileEnd == true
        if !refreshCueSheets,
           let cached = await cueSheetCache.sheet(path: item.path, version: version, trustsListedSize: !readsPastEnd) { return cached }
        func read(_ requestedLength: Int64) async throws -> Data {
            let data = try await CueSheetScanCache.wholeSheet(listedSize: item.size, requestedLength: requestedLength) { [self] length in
                try await self.fetchScanRange(path: item.path, offset: 0, length: length)
            }
            await cueSheetCache.storeSheet(data, path: item.path, version: version, requestedLength: requestedLength)
            return data
        }
        do {
            return try await read(CueSheetScanCache.requestLength(listedSize: item.size, readsPastEnd: readsPastEnd))
        } catch where readsPastEnd && item.size > 0 && Self.refusesReadPastEnd(error) {
            return try await read(CueSheetScanCache.requestLength(listedSize: item.size, readsPastEnd: false))
        }
    }

    func retainedDiscTracks(
        _ item: RemoteFileItem, priorEntry: SourceSyncIndexedItem?, siblings: SidecarHintResolver.DirectoryIndex,
        tracksAtPath: (String) -> [Song]?
    ) -> [Song] {
        if siblings.hasTwin(ofFileNamed: item.name), !(connector is any StableProviderSongIdentityConnector) {
            return (tracksAtPath(item.path) ?? []).filter { $0.filePath.utf8.elementsEqual(item.path.utf8) }
        }
        let oldPath = priorEntry?.path ?? item.path
        guard oldPath != item.path, let movedTracks = tracksAtPath(oldPath) else { return tracksAtPath(item.path) ?? [] }
        return movedTracks.map { track in
            var moved = track
            moved.filePath = item.path
            if moved.cueSheetPath == oldPath { moved.cueSheetPath = item.path }
            return moved
        }
    }

    /// 曲库里这张整轨镜像现有的分轨：扫描索引里记着的，不够 `expected` 条再加上路径对得上的。索引可能比曲库旧，
    /// 只看索引会漏掉后来才找到的那一轨；旧版本还会把同一条记两次，只算一条。
    private func storedCueTracks(
        atPath path: String, entry: SourceSyncIndexedItem?, existing: ScanExistingSongs, exact: Bool, expected: Int
    ) -> [Song] {
        var tracks: [Song] = []
        var known: Set<String> = []
        if let entry {
            for id in entry.songIDs where !known.contains(id) && canReuseIndexedID(id, for: entry, existing: existing) {
                guard let song = existing[id], song.isCueTrack, !exact || song.filePath.utf8.elementsEqual(path.utf8) else { continue }
                tracks.append(song)
                known.insert(id)
            }
        }
        guard tracks.count < expected, existing.count > 0,
              !(connector is any StableProviderSongIdentityConnector) else { return tracks }
        return tracks + existing.cueTracks(atPath: path, sourceID: sourceID).filter {
            !known.contains($0.id) && (!exact || $0.filePath.utf8.elementsEqual(path.utf8))
        }
    }

    /// 没读出来的表切的一条分轨原样留着，只跟上整轨文件现在的路径、大小和版本。
    private nonisolated static func keeping(
        _ track: Song, sheet: String, path: String, size: Int64, modified: Date?, revision: String?
    ) -> Song {
        var kept = track
        kept.filePath = path
        kept.cueSheetPath = sheet
        if size > 0 { kept.fileSize = size }
        kept.lastModified = track.lastModified ?? modified
        kept.revision = revision ?? track.revision
        return kept
    }

    /// 读出来的 .cue 都没说到这张镜像：曲库里由没读出来的表切的分轨原样留着（见 `UnreadCueSheets.sheetToKeep`）。
    func retainedCueTracks(
        _ item: RemoteFileItem, sheets: UnreadCueSheets, priorEntry: SourceSyncIndexedItem?, existing: ScanExistingSongs, hasTwin: Bool = false
    ) -> [Song] {
        var tracks = storedCueTracks(atPath: item.path, entry: priorEntry, existing: existing,
                                    exact: hasTwin && !(connector is any StableProviderSongIdentityConnector), expected: .max)
        if tracks.isEmpty, connector is any StableProviderSongIdentityConnector {
            // 按条目 ID 认文件的源平时不按路径找分轨；扫描索引丢了的时候只剩这一个线索，不找整张就被当成没了。
            for path in Set([item.path, priorEntry?.path ?? item.path]).sorted() {
                tracks += existing.cueTracks(atPath: path, sourceID: sourceID)
            }
        }
        return tracks.filter { !$0.isDiscImageTrack }
            .sorted { ($0.cueStartTime ?? 0, $0.id) < ($1.cueStartTime ?? 0, $1.id) }
            .compactMap { track in
                guard let sheet = sheets.sheetToKeep(for: track, imagePath: item.path) else { return nil }
                return Self.keeping(track, sheet: sheet, path: item.path, size: item.size,
                                    modified: item.modifiedDate, revision: item.revision)
            }
    }

    /// 照 CUE 重建的分轨接上曲库里原来那一行的 ID（见 `CueTrackRescanPolicy.storedRows`），一个 ID 只给一轨。
    func reuseCueSongIdentities(
        in incoming: inout [Song], entry: SourceSyncIndexedItem?, existing: ScanExistingSongs, sheets: UnreadCueSheets, hasTwin: Bool = false
    ) {
        guard let image = incoming.first else { return }
        let path = image.filePath
        let storedTracks = storedCueTracks(
            atPath: path, entry: entry, existing: existing,
            exact: hasTwin && !(connector is any StableProviderSongIdentityConnector), expected: sheets.isEmpty ? incoming.count : .max
        )
        let rows = CueTrackRescanPolicy.storedRows(for: incoming, among: storedTracks)
        CueTrackRescanPolicy.shareImageTags(in: &incoming, stored: rows)
        let followsPath = !(connector is any StableProviderSongIdentityConnector)
        var taken = Set(rows.compactMap { $0?.id })
        for (index, row) in rows.enumerated() {
            if let row {
                incoming[index].id = row.id
                incoming[index].dateAdded = row.dateAdded
                continue
            }
            // 旧位置重新放入一张盘时，移动过的分轨仍占用按旧路径生成的 ID；这张镜像里别的轨接走的 ID 也不能再给。
            let generatedID = incoming[index].id
            incoming[index].id = PathSongIdentityPolicy.unoccupiedID(
                generatedID: generatedID, path: path,
                existingPath: { id in taken.contains(id) ? "" : followsPath ? existing.originalFilePath(forID: id) : nil },
                collisionID: { hash("\(generatedID):file-rename:\($0)") }
            )
            taken.insert(incoming[index].id)
        }
        // 同一张镜像的另一份 .cue 这一轮没读出来：它切的分轨照旧留着。
        for track in storedTracks where !taken.contains(track.id) {
            guard let sheet = sheets.unreadSheet(cutting: track, imagePath: path) else { continue }
            incoming.append(Self.keeping(track, sheet: sheet, path: path, size: image.fileSize,
                                         modified: image.lastModified, revision: image.revision))
        }
        if storedTracks.count > incoming.count {
            plog("⚠️ CUE image id=\(RemoteLocationFingerprint.key(path)) builds \(incoming.count) track(s), library holds \(storedTracks.count)")
        }
    }
}
