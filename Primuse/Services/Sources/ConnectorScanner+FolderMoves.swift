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
        for item: RemoteFileItem, entry: SourceSyncIndexedItem?, existing: ScanExistingSongs
    ) -> String? {
        if let entry, entry.songIDs.count == 1, let id = entry.songIDs.first,
           canReuseIndexedID(id, for: entry, existing: existing), let song = existing[id], !song.isCueTrack {
            return id
        }
        return existing.songID(forOriginalPath: item.path)
    }

    private struct FileMatch: Hashable {
        let name: String
        let size: Int64
        let modified: Int64?
        let revision: String?

        init?(_ item: SourceSyncIndexedItem) {
            guard !item.isDirectory, item.size > 0, !item.songIDs.isEmpty,
                  item.path.hasPrefix("/"), item.stableKey == "path:\(item.path.lowercased())",
                  let version = CueSheetScanCache.FileVersion(
                    size: item.size, modifiedDate: item.modifiedDate, revision: item.revision
                  ) else { return nil }
            name = item.displayName ?? (item.path as NSString).lastPathComponent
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
            guard let item = index["path:\(song.filePath.lowercased())"], item.seenEpoch == epoch,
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
                      return existing.start.isLibraryRow(at: pos) && existing.start.paths[pos] == original.path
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
                    guard let incoming = upserts[newID], incoming.filePath == target.path,
                          let matches = previous[incoming.cueStartTime], matches.count == 1,
                          let stored = matches.first, stored.filePath == old.path,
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
        var idsByPath: [String: [String]] = [:]
        var count = 0
        for i in start.paths.indices {
            if i.isMultiple(of: 1024) { try Task.checkCancellation() }
            let path = start.paths[i]
            guard let slash = path.lastIndex(of: "/"), names.contains(path[path.index(after: slash)...]) else { continue }
            count += 1
            if count > LibraryScale.maxMaterializedRows { return [:] }
            idsByPath[path, default: []].append(start.ids[i])
        }
        var originals: [FileMatch: SourceSyncIndexedItem] = [:]
        for (path, ids) in idsByPath {
            let key = "path:\(path.lowercased())"
            let item: SourceSyncIndexedItem
            if let indexed = index[key] {
                guard indexed.seenEpoch != epoch, indexed.path == path, Set(indexed.songIDs) == Set(ids) else { continue }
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
                if let confirming = connector as? any DestructiveDirectoryListingConfirmingConnector {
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
            if songContentChanged(existing: song, incoming: incoming) {
                song = incoming
                song.id = stored.id
                song.dateAdded = stored.dateAdded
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

    func reuseCueSongIdentities(in incoming: inout [Song], entry: SourceSyncIndexedItem?, existing: ScanExistingSongs) {
        guard let path = incoming.first?.filePath else { return }
        func trackKey(_ song: Song) -> String? {
            song.isoAudioTrack?.key ?? (song.sacdTrackNumber ?? song.trackNumber).map(String.init)
        }
        var storedTracks: [Song] = []
        if let entry {
            for id in entry.songIDs where canReuseIndexedID(id, for: entry, existing: existing) {
                if let song = existing[id], song.isCueTrack { storedTracks.append(song) }
            }
        }
        if storedTracks.count < incoming.count, existing.count > 0,
           !(connector is any StableProviderSongIdentityConnector) {
            let atPath = existing.catalog?.preparedCueTracks(atPath: path)
                ?? existing.startingSongs.filter { $0.sourceID == sourceID && $0.filePath == path && $0.isCueTrack }
            let known = Set(storedTracks.map(\.id))
            storedTracks.append(contentsOf: atPath.filter { !known.contains($0.id) })
        }
        let prior = Dictionary(grouping: storedTracks, by: trackKey)
        let counts = Dictionary(grouping: incoming.indices, by: { trackKey(incoming[$0]) })
        let usesProviderID = connector is any StableProviderSongIdentityConnector
        for index in incoming.indices {
            let song = incoming[index]
            let key = trackKey(song)
            let matches = prior[key] ?? []
            let exact = matches.filter { $0.cueSheetPath == song.cueSheetPath && $0.cueStartTime == song.cueStartTime }
            var stored = exact.count == 1 ? exact.first
                : (matches.count == 1 && counts[key]?.count == 1 ? matches.first : nil)
            if stored == nil, !usesProviderID, let cuePath = song.cueSheetPath {
                for rawForm in [
                    (song.filePath, cuePath),
                    (song.filePath.decomposedStringWithCanonicalMapping, cuePath.decomposedStringWithCanonicalMapping),
                ] {
                    let legacyKey: String
                    if let iso = song.isoAudioTrack {
                        legacyKey = iso.key
                    } else if let num = song.sacdTrackNumber ?? song.trackNumber {
                        let frames = Int(((song.cueStartTime ?? 0) * 75.0).rounded())
                        legacyKey = "\(num)@\(frames)"
                    } else {
                        continue
                    }
                    let legacyID = hash("\(sourceID):\(rawForm.0)#cue:\(rawForm.1)#track:\(legacyKey)")
                    if let legacy = existing[legacyID],
                       legacy.isCueTrack,
                       existing.originalFilePath(forID: legacyID) == song.filePath {
                        stored = legacy
                        break
                    }
                }
            }
            if let stored {
                incoming[index].id = stored.id
                incoming[index].dateAdded = stored.dateAdded
            } else if !usesProviderID {
                // 旧位置重新放入一张盘时，移动过的分轨仍占用按旧路径生成的 ID。
                incoming[index].id = PathSongIdentityPolicy.unoccupiedID(
                    generatedID: song.id, path: song.filePath, existingPath: existing.originalFilePath(forID:),
                    collisionID: { hash("\(song.id):file-rename:\($0)") }
                )
            }
        }
    }
}
