import CryptoKit
import Foundation
import PrimuseKit

/// Scans a Synology NAS for audio files and extracts metadata
actor SynologyScanner {
    private let api: SynologyAPI
    private let sourceID: String
    private static let isoBaseMediaExtensions: Set<String> = ["m4a", "m4b", "m4r", "mp4", "m4v", "mov", "alac"]
    /// Song IDs whose metadata/title source was actually inspected by this
    /// scanner run. ScanService drains this set before publishing each batch
    /// so MetadataBackfillService does not issue the same remote Range reads.
    // crash-pattern: allow song-id-collection-property drained per scan batch via takeMetadataInspectedSongIDs()
    private var pendingMetadataInspectedSongIDs: Set<String> = []
    // crash-pattern: allow library-array-property drained per intermediate scan flush via takePendingChangedSongs()
    private var pendingChangedSongs: [Song] = []
    private var folderCoversByDirectory: [String: String?] = [:]
    private let cueSheetCache: CueSheetScanCache
    private let requestPauses: [TimeInterval]

    init(api: SynologyAPI, sourceID: String, requestPauses: [TimeInterval] = ScanRequestRetryPolicy.pauses) {
        self.api = api
        self.sourceID = sourceID
        self.requestPauses = requestPauses
        self.cueSheetCache = CueSheetScanCache(directory: CueSheetScanCache.directory(sourceID: sourceID))
    }

    struct ScanUpdate: Sendable {
        var scannedCount: Int
        var mutationCount: Int = 0
        var totalCount: Int
        var currentFile: String
        // crash-pattern: allow library-array-property empty on all live catalog-backed scans; populated only in direct unit tests
        var songs: [Song]
        var resumeState: SourceScanResumeState? = nil
        var fileWalkOutcome: ConnectorScanner.FileWalkOutcome? = nil
    }

    func takeMetadataInspectedSongIDs() -> Set<String> {
        let ids = pendingMetadataInspectedSongIDs
        pendingMetadataInspectedSongIDs.removeAll(keepingCapacity: true)
        return ids
    }

    func takePendingChangedSongs() -> [Song] {
        let rows = pendingChangedSongs
        pendingChangedSongs.removeAll(keepingCapacity: true)
        return rows
    }

    private func recordChangedSong(_ song: Song, in existing: ScanExistingSongs, allSongs: inout ScanSongAccumulator, mutationCount: inout Int, pendingRootRepairs: inout Set<String>) {
        let wasRepaired = pendingRootRepairs.remove(song.id) != nil
        guard wasRepaired || existing[song.id] != song else { return }
        if let idx = allSongs.index(ofID: song.id) {
            allSongs[idx] = song
        } else {
            allSongs.append(song)
        }
        existing.update(song)
        pendingChangedSongs.append(song)
        mutationCount += 1
    }

    func scan(
        directories: [String],
        existingSongs: [Song] = [],
        startingCount: Int = 0,
        resumeState: SourceScanResumeState? = nil,
        existingCatalog: ScanExistingSongsFromCatalog? = nil
    ) -> AsyncThrowingStream<ScanUpdate, Error> {
        pendingMetadataInspectedSongIDs.removeAll(keepingCapacity: true)
        pendingChangedSongs.removeAll(keepingCapacity: true)
        folderCoversByDirectory.removeAll()
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                do {
                    let dirs = Self.deduplicateDirectories(directories)
                    let totalCount = 0
                    var pendingRootRepairs: Set<String> = []
                    let existing: ScanExistingSongs
                    var allSongs: ScanSongAccumulator
                    if let existingCatalog {
                        _ = SourceFileMovePlan.repairingLegacyRootMoves(in: existingCatalog.rootRepairInput(root: "/"), root: "/") {
                            pendingRootRepairs.insert($0.id)
                            existingCatalog.overrideStartState($0)
                        }
                        existing = ScanExistingSongs(catalog: existingCatalog)
                        allSongs = ScanSongAccumulator(catalog: existing)
                    } else {
                        let repaired = SourceFileMovePlan.repairingLegacyRootMoves(in: existingSongs, root: "/") {
                            pendingRootRepairs.insert($0.id)
                        }
                        existing = ScanExistingSongs(repaired, sourceID: sourceID, matchesOriginalPaths: true)
                        allSongs = ScanSongAccumulator(repaired)
                    }
                    let carriesSnapshot = existingCatalog == nil
                    let initialCount = max(existing.count, startingCount)
                    var count = initialCount
                    var mutationCount = 0
                    let usableResumeState = resumeState?.isUsable == true ? resumeState : nil
                    var syncIndex = usableResumeState?.index ?? [:]
                    var encounteredSongIDs = usableResumeState?.encounteredSongIDs ?? []
                    var pendingSet: Set<String> = []
                    let initialPending = usableResumeState?.pendingDirectories ?? dirs
                    var pendingDirectories = initialPending.filter { pendingSet.insert($0).inserted }
                    var visitedDirectories: Set<String> = []
                    var failedDirectories: [String] = []
                    var listingRetries = ScanDirectoryRetryLedger(pauses: requestPauses)
                    var firstDirectoryError: Error?
                    var lastListingError: Error?

                    continuation.yield(
                        ScanUpdate(
                            scannedCount: count, mutationCount: mutationCount, totalCount: totalCount,
                            currentFile: pendingDirectories.last ?? "", songs: carriesSnapshot ? allSongs.songs : [],
                            resumeState: SourceScanResumeState(pendingDirectories: pendingDirectories, encounteredSongIDs: encounteredSongIDs, index: syncIndex)
                        )
                    )

                    while !pendingDirectories.isEmpty {
                        guard let next = pendingDirectories.lastIndex(where: { listingRetries.admits($0) }) else {
                            // 剩下的是刚才没列出来的，或者 NAS 不应答了：歇一会儿再列一趟，歇够次数就停下，没列的留给续扫。
                            guard let pause = listingRetries.nextRound() else {
                                firstDirectoryError = lastListingError ?? firstDirectoryError
                                failedDirectories += pendingDirectories.reversed()
                                break
                            }
                            try await Task.sleep(for: .seconds(pause))
                            continue
                        }
                        let directory = pendingDirectories.remove(at: next)
                        pendingSet.remove(directory)
                        guard visitedDirectories.insert(directory).inserted else { continue }
                        try Task.checkCancellation()
                        let inFlightResumeState = SourceScanResumeState(
                            pendingDirectories: pendingDirectories + [directory] + failedDirectories,
                            encounteredSongIDs: encounteredSongIDs, index: syncIndex
                        )
                        continuation.yield(
                            ScanUpdate(
                                scannedCount: count, mutationCount: mutationCount, totalCount: totalCount,
                                currentFile: directory, songs: carriesSnapshot ? allSongs.songs : [], resumeState: inFlightResumeState
                            )
                        )

                        do {
                            let childDirectories = try await scanDirectory(
                                path: directory, allSongs: &allSongs, count: &count, mutationCount: &mutationCount,
                                totalCount: totalCount, existing: existing, pendingRootRepairs: &pendingRootRepairs,
                                carriesSnapshot: carriesSnapshot, encounteredSongIDs: &encounteredSongIDs,
                                syncIndex: &syncIndex, resumeState: inFlightResumeState, continuation: continuation
                            )
                            listingRetries.noteListed()
                            for child in childDirectories.sorted().reversed()
                            where !visitedDirectories.contains(child) && !failedDirectories.contains(child) && pendingSet.insert(child).inserted {
                                pendingDirectories.append(child)
                            }
                            continuation.yield(
                                ScanUpdate(
                                    scannedCount: count, mutationCount: mutationCount, totalCount: totalCount,
                                    currentFile: "", songs: carriesSnapshot ? allSongs.songs : [],
                                    resumeState: SourceScanResumeState(pendingDirectories: pendingDirectories + failedDirectories, encounteredSongIDs: encounteredSongIDs, index: syncIndex)
                                )
                            )
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            if ConnectorScanner.listsAgainLater(directory, after: error, &listingRetries, &pendingDirectories) {
                                pendingSet.insert(directory)
                                visitedDirectories.remove(directory)
                                lastListingError = error
                                continue
                            }
                            if firstDirectoryError == nil { firstDirectoryError = error }
                            if !failedDirectories.contains(directory) { failedDirectories.append(directory) }
                            plog("⚠️ Failed to scan directory \(directory): \(error.localizedDescription)")
                            // 登录失效这类整个源都一样的问题：没走到的文件夹一并留给继续扫描，不再逐个去撞；已有的歌不动。
                            if ConnectorScanner.stopsWalk(error) != nil { failedDirectories += pendingDirectories.reversed(); pendingDirectories.removeAll() }
                            continuation.yield(
                                ScanUpdate(
                                    scannedCount: count, mutationCount: mutationCount, totalCount: totalCount,
                                    currentFile: directory, songs: carriesSnapshot ? allSongs.songs : [],
                                    resumeState: SourceScanResumeState(pendingDirectories: pendingDirectories + failedDirectories, encounteredSongIDs: encounteredSongIDs, index: syncIndex)
                                )
                            )
                        }
                    }

                    for id in pendingRootRepairs where encounteredSongIDs.contains(id) {
                        if let repaired = existing[id] {
                            pendingChangedSongs.append(repaired)
                            mutationCount += 1
                        }
                    }
                    pendingRootRepairs.removeAll()

                    if firstDirectoryError == nil {
                        try existing.compareTerminalDeletions(encountered: encounteredSongIDs)
                        if carriesSnapshot {
                            allSongs.removeAll { encounteredSongIDs.contains($0.id) == false }
                            count = allSongs.count
                        } else {
                            count = allSongs.countIDs(in: encounteredSongIDs)
                        }
                    }

                    continuation.yield(
                        ScanUpdate(
                            scannedCount: count, mutationCount: mutationCount, totalCount: totalCount,
                            currentFile: "", songs: carriesSnapshot ? allSongs.songs : [],
                            resumeState: SourceScanResumeState(pendingDirectories: failedDirectories, encounteredSongIDs: encounteredSongIDs, index: syncIndex),
                            fileWalkOutcome: firstDirectoryError == nil ? .complete : .incomplete
                        )
                    )
                    continuation.finish(throwing: firstDirectoryError)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    private func scanDirectory(
        path: String, allSongs: inout ScanSongAccumulator, count: inout Int, mutationCount: inout Int,
        totalCount: Int, existing: ScanExistingSongs, pendingRootRepairs: inout Set<String>,
        carriesSnapshot: Bool, encounteredSongIDs: inout Set<String>,
        syncIndex: inout [String: SourceSyncIndexedItem], resumeState: SourceScanResumeState,
        continuation: AsyncThrowingStream<ScanUpdate, Error>.Continuation
    ) async throws -> [String] {
        try Task.checkCancellation()
        let items = try await api.listDirectory(path: path)
        try existing.prepareDirectory(path)

        // Build filename lookup tables for sidecar detection.
        let nameByLowercase = Dictionary(items.map { ($0.name.lowercased(), $0.name) }, uniquingKeysWith: { first, _ in first })
        // 只差大小写或 Unicode 写法的文件名:这些文件只认字节完全相同的路径,理由见 `ConnectorScanner.preferredSongID`。
        let twinNames = Set(items.map(\.name).filter { !nameByLowercase[$0.lowercased()]!.utf8.elementsEqual($0.utf8) }.map { $0.lowercased() })
        func physicalSongID(for path: String) -> String {
            let hasTwin = !twinNames.isEmpty && twinNames.contains((path as NSString).lastPathComponent.lowercased())
            if let id = existing.songID(forExactPath: path) ?? (hasTwin ? nil : existing.songID(forOriginalPath: path)) { return id }
            return PathSongIdentityPolicy.unoccupiedID(
                generatedID: generateID(sourceID: sourceID, path: path), path: path, existingPath: { existing.originalFilePath(forID: $0) },
                collisionID: { self.generateID(sourceID: self.sourceID, path: "\(path):file-rename:\($0)") })
        }
        // 歌词还多一档 `<曲名>.<语言>.vtt` 的命名, 判定要连整个目录一起看。
        // 和上面的字典一样每个目录只建一次, 每首歌只查表。
        let languageTaggedLyrics = LanguageTaggedLyricsIndex(fileNames: items.filter { !$0.isDirectory }.map(\.name))
        let cueListing = try await loadCueTracks(from: items)
        let cueTracksByAudioPath = cueListing.tracks
        // CUE 分轨按曲目分开放的歌词:只有这个目录真有 CUE 镜像时才分析文件名。
        let cueTrackLyricCandidates: [SynologyAPI.FileItem]
        if cueTracksByAudioPath.isEmpty {
            cueTrackLyricCandidates = []
        } else {
            let files = items.filter { !$0.isDirectory }
            cueTrackLyricCandidates = CueTrackLyricsSidecarPolicy.candidateIndices(in: files.map(\.name)).map { files[$0] }
        }
        let coverNames = PrimuseConstants.folderCoverNames  // cover.jpg, folder.jpg, etc.

        // Detect folder-level cover sidecar (e.g., cover.jpg in this directory).
        // A broad library root like /music/cover.jpg should not become every
        // flat-folder song's cover.
        let coverExts = PrimuseConstants.supportedCoverExtensions
        var folderCoverPath: String?
        if !Self.isGenericMusicDirectory(path) {
            outer: for name in coverNames {
                for ext in coverExts {
                    let fileName = "\(name).\(ext)"
                    if let actualName = nameByLowercase[fileName.lowercased()] {
                        folderCoverPath = (path as NSString).appendingPathComponent(actualName)
                        break outer
                    }
                }
            }
            // 没有 cover.jpg 这类时,再认和文件夹同名的图片(书名/书名.jpg)。
            if folderCoverPath == nil,
               let named = FolderCoverNamePolicy.namedCover(
                   among: items.filter { !$0.isDirectory }.map(\.name), folderName: (path as NSString).lastPathComponent
               ) {
                folderCoverPath = (path as NSString).appendingPathComponent(named)
            }
        }
        // 分碟子文件夹(CD1、Disc 2…)自己没有封面图时用上一层专辑文件夹的, 和其它文件源的
        // 扫描一致: 有文件夹封面就不必为封面去读音频。
        folderCoversByDirectory[path] = .some(folderCoverPath)
        if folderCoverPath == nil,
           let parent = DiscFolderPolicy.parentDirectory(ofDiscFolder: path),
           !Self.isGenericMusicDirectory(parent) {
            folderCoverPath = await albumFolderCover(ofDiscFolderParent: parent)
        }

        var childDirectories: [String] = []
        for item in items {
            try Task.checkCancellation()
            if item.isDirectory {
                childDirectories.append(item.path)
                recordSyncItem(item, parentPath: path, songIDs: [], in: &syncIndex)
            } else {
                let ext = (item.name as NSString).pathExtension.lowercased()
                if SourceArtistArtworkCatalog.isSupportedCandidateFileName(item.name) {
                    recordSyncItem(item, parentPath: path, songIDs: [], in: &syncIndex)
                }
                let isStem = EmbeddedMediaTrackInventory.isStemFileName(item.name)
                if PrimuseConstants.supportedMusicVideoExtensions.contains(ext), !isStem {
                    let baseName = (item.name as NSString).deletingPathExtension
                    guard !Self.hasSameNameAudio(baseName: baseName, nameByLowercase: nameByLowercase) else { continue }
                    let songID = physicalSongID(for: item.path)
                    encounteredSongIDs.insert(songID)
                    recordSyncItem(item, parentPath: path, songIDs: [songID], hasTwin: twinNames.contains(item.name.lowercased()), in: &syncIndex)
                    try scanStandaloneVideo(
                        item: item, ext: ext, songID: songID, nameByLowercase: nameByLowercase,
                        languageTaggedLyrics: languageTaggedLyrics, folderCoverPath: folderCoverPath,
                        allSongs: &allSongs, count: &count, mutationCount: &mutationCount, totalCount: totalCount,
                        existing: existing, pendingRootRepairs: &pendingRootRepairs, carriesSnapshot: carriesSnapshot,
                        resumeState: resumeState, continuation: continuation
                    )
                    continue
                }
                let isSTRM = PrimuseConstants.supportedStreamDescriptorExtensions.contains(ext)
                guard PrimuseConstants.supportedAudioExtensions.contains(ext) || isStem || isSTRM else { continue }
                // .cue 这一轮没读出来：它切的分轨照旧留着，不当成没了，也不把整轨另算成一首。
                let retained = cueListing.unreadSheets.isEmpty ? [] : existing.cueTracks(atPath: item.path, sourceID: sourceID)
                    .filter { (!twinNames.contains(item.name.lowercased()) || $0.filePath.utf8.elementsEqual(item.path.utf8)) && $0.cueSheetPath.map(cueListing.unreadSheets.contains) == true }
                encounteredSongIDs.formUnion(retained.map(\.id))
                if !cueTracksByAudioPath.isEmpty, let descriptors = cueTracksByAudioPath[Data(item.path.utf8)], !descriptors.isEmpty {
                    let cueSongs = await buildCueSongs(
                        from: item,
                        descriptors: descriptors,
                        lyricCandidates: cueTrackLyricCandidates,
                        cueImageCount: cueTracksByAudioPath.count
                    )
                    recordSyncItem(item, parentPath: path, songIDs: (cueSongs + retained).map(\.id), hasTwin: twinNames.contains(item.name.lowercased()), in: &syncIndex)
                    for var song in cueSongs {
                        pendingMetadataInspectedSongIDs.insert(song.id)
                        encounteredSongIDs.insert(song.id)
                        count += 1
                        if let old = existing[song.id] {
                            try existing.checkCatalogFailure()
                            song.dateAdded = old.dateAdded
                            song = SongUserMetadataPolicy.preservingUserEdits(from: old, in: song)
                        } else {
                            try existing.checkCatalogFailure()
                        }
                        recordChangedSong(song, in: existing, allSongs: &allSongs, mutationCount: &mutationCount, pendingRootRepairs: &pendingRootRepairs)
                    }
                    continuation.yield(ScanUpdate(
                        scannedCount: count, mutationCount: mutationCount, totalCount: totalCount,
                        currentFile: item.name, songs: carriesSnapshot ? allSongs.songs : [], resumeState: resumeState
                    ))
                    continue
                }
                if !retained.isEmpty {
                    recordSyncItem(item, parentPath: path, songIDs: retained.map(\.id), hasTwin: twinNames.contains(item.name.lowercased()), in: &syncIndex)
                    continue
                }
                if ext == "iso" {
                    if cueListing.invalidDiscPaths.contains(item.path) {
                        let retained = (existing.discTracks(atPath: item.path) ?? []).filter { !twinNames.contains(item.name.lowercased()) || $0.filePath.utf8.elementsEqual(item.path.utf8) }
                        encounteredSongIDs.formUnion(retained.map(\.id))
                        recordSyncItem(item, parentPath: path, songIDs: retained.map(\.id), hasTwin: twinNames.contains(item.name.lowercased()), in: &syncIndex)
                    }
                    continue
                }
                let songID = physicalSongID(for: item.path)
                encounteredSongIDs.insert(songID)
                recordSyncItem(item, parentPath: path, songIDs: [songID], hasTwin: twinNames.contains(item.name.lowercased()), in: &syncIndex)

                // Detect sidecar files by name (no download needed)
                let baseName = (item.name as NSString).deletingPathExtension
                let parentDir = (item.path as NSString).deletingLastPathComponent

                // Lyrics sidecar: prefer song.lrc, then song.ttml.
                let lyricsRef = Self.sameNameLyricsPath(
                    baseName: baseName, in: parentDir, nameByLowercase: nameByLowercase, languageTagged: languageTaggedLyrics
                )

                // Cover sidecar: song.jpg → song-cover.jpg → folder-level cover.jpg
                var coverRef: String?
                for coverExt in PrimuseConstants.supportedCoverExtensions {
                    // Priority 1: same-name (song.jpg)
                    let songCover = baseName + ".\(coverExt)"
                    if let actualName = nameByLowercase[songCover.lowercased()] {
                        coverRef = (parentDir as NSString).appendingPathComponent(actualName)
                        break
                    }
                    // Priority 2: name-cover pattern (song-cover.jpg)
                    let nameCover = baseName + "-cover.\(coverExt)"
                    if let actualName = nameByLowercase[nameCover.lowercased()] {
                        coverRef = (parentDir as NSString).appendingPathComponent(actualName)
                        break
                    }
                }
                if coverRef == nil { coverRef = folderCoverPath }

                let mvRef = Self.sameNameSidecarPath(
                    baseName: baseName, extensions: PrimuseConstants.supportedMusicVideoExtensions,
                    in: parentDir, nameByLowercase: nameByLowercase
                )

                let priorForPath = existing[songID]
                try existing.checkCatalogFailure()
                if var old = priorForPath {
                    let sizeSame = old.fileSize == item.size
                    let mtimeSame: Bool
                    if let a = old.lastModified, let b = item.modifiedTime {
                        mtimeSame = abs(a.timeIntervalSince1970 - b.timeIntervalSince1970) < 1
                    } else {
                        mtimeSame = true
                    }
                    let contentSame = isSTRM
                        ? STRMRevision.wrapperMatches(songRevision: old.revision, wrapperRevision: nil, wrapperSize: item.size, wrapperModifiedDate: item.modifiedTime)
                        : (sizeSame && mtimeSame)
                    if contentSame {
                        old.filePath = item.path
                        if old.lastModified == nil, let remoteMtime = item.modifiedTime { old.lastModified = remoteMtime }
                        if !isSTRM, old.revision == nil {
                            old.revision = SynologyFileRevisionPolicy.revision(size: item.size, modifiedDate: item.modifiedTime)
                        }
                        if let coverRef, old.coverArtFileName != coverRef, !SourceImageCoverPrecedencePolicy.keepsEmbeddedCover(of: old, over: coverRef) { old.coverArtFileName = coverRef }
                        if let lyricsRef, old.lyricsFileName != lyricsRef { old.lyricsFileName = lyricsRef }
                        if let mvRef {
                            old.mvPath = mvRef
                        } else if Self.isSameNameMusicVideoSidecar(old.referencedMusicVideoPath, baseName: baseName, in: parentDir) {
                            old.mvPath = nil
                        }
                        if baseName.contains(" _ ") {
                            let parsedTitle = MediaMetadataTextRepair.fileNameTitle(from: item.name) ?? baseName
                            let parsedArtist = MediaMetadataTextRepair.fileNameArtist(from: item.name)
                            if old.title == baseName || MediaMetadataTextRepair.isSuspicious(old.title) { old.title = parsedTitle }
                            if old.artistName == nil || MediaMetadataTextRepair.isSuspicious(old.artistName) {
                                old.artistName = parsedArtist
                                old.sourceArtistNames = nil
                            }
                            pendingMetadataInspectedSongIDs.insert(old.id)
                        }
                        recordChangedSong(old, in: existing, allSongs: &allSongs, mutationCount: &mutationCount, pendingRootRepairs: &pendingRootRepairs)
                        continue
                    }
                }

                count += 1
                continuation.yield(ScanUpdate(
                    scannedCount: count, mutationCount: mutationCount, totalCount: totalCount,
                    currentFile: item.name, songs: carriesSnapshot ? allSongs.songs : [], resumeState: resumeState
                ))

                var song: Song
                if isSTRM {
                    guard let parsed = await extractSTRMSong(item: item) else { continue }
                    song = parsed
                    pendingMetadataInspectedSongIDs.insert(songID)
                } else {
                    song = buildBareSong(item: item, ext: ext)
                }
                song.id = songID
                if let coverRef { song.coverArtFileName = coverRef }
                if let lyricsRef { song.lyricsFileName = lyricsRef }
                if let mvRef {
                    song.mvPath = mvRef
                } else if let old = priorForPath,
                          !Self.isSameNameMusicVideoSidecar(old.referencedMusicVideoPath, baseName: baseName, in: parentDir) {
                    song.mvPath = old.referencedMusicVideoPath
                }
                song.lastModified = item.modifiedTime
                if let old = priorForPath {
                    song.dateAdded = old.dateAdded
                    song = SongUserMetadataPolicy.preservingUserEdits(from: old, in: song)
                }
                recordChangedSong(song, in: existing, allSongs: &allSongs, mutationCount: &mutationCount, pendingRootRepairs: &pendingRootRepairs)

                if count % 3 == 0 {
                    continuation.yield(ScanUpdate(
                        scannedCount: count, mutationCount: mutationCount, totalCount: totalCount,
                        currentFile: item.name, songs: carriesSnapshot ? allSongs.songs : [], resumeState: resumeState
                    ))
                }
            }
        }
        return childDirectories
    }

    /// Build the authoritative inventory row without downloading audio bytes.
    /// The shared metadata backfill service owns bounded header/tail reads, so
    /// a large NAS directory becomes visible at listing speed instead of one
    /// serial metadata request per file. CUE and STRM descriptors stay on their
    /// specialized paths because their virtual identity depends on contents.
    private func buildBareSong(item: SynologyAPI.FileItem, ext: String) -> Song {
        let fileBaseName = (item.name as NSString).deletingPathExtension
        let title = MediaMetadataTextRepair.fileNameTitle(from: item.name) ?? fileBaseName
        let artist = MediaMetadataTextRepair.fileNameArtist(from: item.name)
        let parentDir = (item.path as NSString).deletingLastPathComponent
        let folderName = (parentDir as NSString).lastPathComponent
        let genericFolders: Set<String> = [
            "music", "音乐", "songs", "audio", "media", "downloads"
        ]
        let album = genericFolders.contains(folderName.lowercased()) ? nil : folderName
        var song = makeSong(
            id: generateID(sourceID: sourceID, path: item.path),
            title: title,
            artist: artist,
            album: album,
            albumArtist: nil,
            trackNumber: nil,
            duration: 0,
            format: AudioFormat.from(fileExtension: ext) ?? .mp3,
            path: item.path,
            size: item.size,
            year: nil,
            genre: nil,
            sampleRate: nil,
            bitRate: nil,
            bitDepth: nil,
            coverArtFileName: nil
        )
        song.lastModified = item.modifiedTime
        song.revision = SynologyFileRevisionPolicy.revision(
            size: item.size,
            modifiedDate: item.modifiedTime
        )
        return song
    }

    private func recordSyncItem(
        _ item: SynologyAPI.FileItem, parentPath: String,
        songIDs: [String], hasTwin: Bool = false,
        in index: inout [String: SourceSyncIndexedItem]
    ) {
        let stableKey = hasTwin ? SourceSyncPathKey.distinct(item.path) : SourceSyncPathKey.plain(item.path)
        index[stableKey] = SourceSyncIndexedItem(
            stableKey: stableKey,
            path: item.path,
            displayName: item.name,
            parentPath: parentPath,
            isDirectory: item.isDirectory,
            songIDs: songIDs,
            size: item.size,
            modifiedDate: item.modifiedTime,
            revision: SynologyFileRevisionPolicy.revision(
                size: item.size,
                modifiedDate: item.modifiedTime
            )
        )
    }

    private struct CueTrackDescriptor: Sendable {
        let cuePath: String
        let cueName: String
        let albumTitle: String?
        let albumPerformer: String?
        let genre: String?
        let year: Int?
        let format: AudioFormat
        let track: CueTrack
    }

    private struct CueListing {
        var tracks: [Data: [CueTrackDescriptor]] = [:]
        var invalidDiscPaths: Set<String> = [], unreadSheets: Set<String> = []
    }

    private func loadCueTracks(from items: [SynologyAPI.FileItem]) async throws -> CueListing {
        var result = CueListing()
        let regularItems = items.filter { !$0.isDirectory }
        let siblingNames = regularItems.map(\.name)
        let filesByName = Dictionary(regularItems.map { (Data($0.name.utf8), $0) }, uniquingKeysWith: { first, _ in first })
        var externalSheets: [ISOAlbumMetadataPolicy.Sidecar] = []
        let ordered = regularItems.filter {
            PrimuseConstants.supportedVirtualTrackExtensions.contains(($0.name as NSString).pathExtension.lowercased())
        }.sorted {
            ($0.name as NSString).pathExtension.lowercased() < ($1.name as NSString).pathExtension.lowercased()
        }
        for cueItem in ordered {
            let cue: CueSheet
            if (cueItem.name as NSString).pathExtension.lowercased() == "iso" {
                let parsed: CueSheet
                do {
                    guard let sheet = try await ISOAudioReader.sheet(fileName: cueItem.name, size: cueItem.size, read: { [api] offset, length in
                        try await api.downloadFileRange(path: cueItem.path, offset: offset, length: Int(length))
                    }) else { continue }
                    parsed = sheet
                } catch where ISOAudioReader.isDiscFormatError(error) || ConnectorScanner.concernsOnlyOneFile(error, sourceType: .synology) {
                    result.invalidDiscPaths.insert(cueItem.path)
                    plog("Skipping Synology ISO track scan for \(cueItem.path): \(error)")
                    continue
                }
                let tagged = try await SACDMetadataXML.loading(
                    into: parsed, imageFileName: cueItem.name,
                    files: regularItems.map { .init(name: $0.name, path: $0.path, size: $0.size) }
                ) { file, offset, length in
                    try await api.downloadFileRange(path: file.path, offset: offset, length: Int(length))
                }
                cue = ISOAlbumMetadataPolicy.merging(tagged, imageFileName: cueItem.name, sidecars: externalSheets)
            } else {
                guard let data = await cueSheetData(for: cueItem), let parsed = CueSheetParser.parse(data: data) else {
                    plog("⚠️ CUE sheet id=\(RemoteLocationFingerprint.key(cueItem.path)) could not be read this time; its known tracks stay")
                    result.unreadSheets.insert(cueItem.path)
                    continue
                }
                if let warning = parsed.scanWarning(path: cueItem.path, byteCount: data.count, listedSize: cueItem.size) { plog("⚠️ \(warning)") }
                cue = parsed
                externalSheets.append(.init(name: cueItem.name, sheet: parsed))
            }

            for cueFile in cue.filesForScanning(sheetFileName: cueItem.name) {
                guard let match = cue.resolveAudioFileName(
                    for: cueFile, sheetFileName: cueItem.name, siblingFileNames: siblingNames
                ), let audioItem = filesByName[Data(match.fileName.utf8)] else {
                    plog("⚠️ Synology CUE: '\(cueItem.name)' references missing file '\(cueFile.name)'")
                    continue
                }
                if match.usedFallback {
                    plog("💿 Synology CUE: '\(cueItem.name)' matched '\(audioItem.name)' (declared '\(cueFile.name)')")
                }
                let ext = (audioItem.name as NSString).pathExtension.lowercased()
                guard var format = AudioFormat.from(fileExtension: ext) else { continue }
                if ext == "dts" {
                    format = .dts
                } else if ext == "wav", await wavContainsDTS(audioItem) {
                    format = .dts
                }

                for track in cueFile.tracks where track.type == "AUDIO" && track.startTime != nil {
                    let identity = CueTrackIdentity(sheet: cue, track: track)
                    result.tracks[Data(audioItem.path.utf8), default: []].append(CueTrackDescriptor(
                        cuePath: cueItem.path, cueName: cueItem.name,
                        albumTitle: identity.albumTitle, albumPerformer: identity.albumArtist,
                        genre: identity.genre, year: identity.year,
                        format: track.isoAudioTrack?.format ?? format, track: track
                    ))
                }
            }
        }
        return result
    }

    private func cueSheetData(for item: SynologyAPI.FileItem) async -> Data? {
        let version = CueSheetScanCache.FileVersion(size: item.size, modifiedDate: item.modifiedTime, revision: nil)
        if let cached = await cueSheetCache.sheet(path: item.path, version: version, trustsListedSize: true) { return cached }
        let requestedLength = CueSheetScanCache.requestLength(listedSize: item.size)
        guard let data = try? await CueSheetScanCache.wholeSheet(listedSize: item.size, requestedLength: requestedLength, read: { [api] in
            try await api.downloadFileHead(path: item.path, maxBytes: Int($0))
        }) else { return nil }
        await cueSheetCache.storeSheet(data, path: item.path, version: version, requestedLength: requestedLength)
        return data
    }

    private func wavContainsDTS(_ item: SynologyAPI.FileItem) async -> Bool {
        let version = CueSheetScanCache.FileVersion(size: item.size, modifiedDate: item.modifiedTime, revision: nil)
        if let cached = await cueSheetCache.wavIsDTS(path: item.path, version: version) { return cached }
        let readSize = min(Int(clamping: item.size), 256 * 1024)
        guard let prefix = try? await api.downloadFileHead(path: item.path, maxBytes: readSize) else { return false }
        let isDTS = FFmpegAudioDecoder.dataContainsDTSSync(prefix)
        await cueSheetCache.storeWAVIsDTS(isDTS, path: item.path, version: version, prefixByteCount: prefix.count, requestedLength: Int64(readSize))
        return isDTS
    }

    private func buildCueSongs(
        from item: SynologyAPI.FileItem,
        descriptors: [CueTrackDescriptor],
        lyricCandidates: [SynologyAPI.FileItem],
        cueImageCount: Int
    ) async -> [Song] {
        var physical: Song
        if (item.name as NSString).pathExtension.lowercased() == "iso" {
            physical = Song(
                id: generateID(sourceID: sourceID, path: item.path), title: item.name,
                duration: 0, fileFormat: .sacdISO, filePath: item.path,
                sourceID: sourceID, fileSize: item.size,
                lastModified: item.modifiedTime,
                revision: SynologyFileRevisionPolicy.revision(size: item.size, modifiedDate: item.modifiedTime)
            )
        } else {
            physical = await extractSongMetadata(
                item: item, ext: (item.name as NSString).pathExtension.lowercased()
            )
        }
        // 每一轨先认自己的分轨歌词;没有时才沿用整轨读出来的(内嵌)歌词。
        let audioBasename = (item.name as NSString).deletingPathExtension
        var trackLyricsBySheet: [String: [Int: String]] = [:]
        if !lyricCandidates.isEmpty {
            for (cuePath, sheetDescriptors) in Dictionary(grouping: descriptors, by: \.cuePath) {
                let assignments = CueTrackLyricsSidecarPolicy.assignments(
                    tracks: sheetDescriptors.map { descriptor in
                        CueTrackLyricsSidecarPolicy.Track(
                            number: descriptor.track.number,
                            title: descriptor.track.title,
                            performer: descriptor.track.performer ?? descriptor.albumPerformer
                        )
                    },
                    audioBaseName: audioBasename,
                    cueBaseName: (sheetDescriptors[0].cueName as NSString).deletingPathExtension,
                    candidateNames: lyricCandidates.map(\.name),
                    cueImageCount: cueImageCount
                )
                trackLyricsBySheet[cuePath] = assignments.mapValues { lyricCandidates[$0].path }
            }
        }
        physical.lastModified = item.modifiedTime
        physical.revision = SynologyFileRevisionPolicy.revision(
            size: item.size,
            modifiedDate: item.modifiedTime
        )
        return descriptors.compactMap { descriptor in
            guard let start = descriptor.track.startTime else { return nil }
            let end = descriptor.track.endTime
                ?? (physical.duration > start ? physical.duration : nil)
            let artist = descriptor.track.performer
                ?? descriptor.albumPerformer
                ?? physical.artistName
            let album = descriptor.track.isoAudioTrack?.albumTitle ?? descriptor.albumTitle ?? physical.albumTitle
            let albumArtist = AlbumGroupingPolicy.resolvedAlbumArtistName(
                albumArtistName: descriptor.albumPerformer ?? physical.albumArtistName,
                trackArtistName: artist
            )
            var song = physical
            song.id = TVScanPipelinePolicy.cueSongID(
                sourceID: sourceID, path: item.path, cuePath: descriptor.cuePath,
                trackNumber: descriptor.track.number, imageTrackKey: descriptor.track.isoAudioTrack?.key
            )
            song.title = descriptor.track.title
                ?? String(
                    format: String(localized: "cue_track_title_format"),
                    descriptor.track.number
                )
            song.artistName = artist
            song.sourceArtistNames = descriptor.track.performer == nil
                && descriptor.albumPerformer == nil
                ? physical.sourceArtistNames
                : nil
            song.albumArtistName = albumArtist
            song.artistID = artist.map { generateID(sourceID: "artist", path: $0.lowercased()) }
            song.albumTitle = album
            song.albumID = album.map {
                generateID(sourceID: "album", path: "\(albumArtist ?? ""):\($0.lowercased())")
            }
            song.trackNumber = descriptor.track.number
            song.duration = end.map { max(0, $0 - start) } ?? 0
            song.fileFormat = descriptor.format
            if descriptor.format == .sacdISO {
                song.sampleRate = 2_822_400
                song.bitDepth = 1
            }
            song.genre = descriptor.genre ?? physical.genre
            song.year = descriptor.year ?? physical.year
            song.cueSheetPath = descriptor.cuePath
            song.cueStartTime = start
            song.cueEndTime = end
            song.applySACDMetadata(from: descriptor.track)
            song.applyReplayGain(from: descriptor.track)
            song.sacdTrackNumber = descriptor.format == .sacdISO ? descriptor.track.number : nil
            song.isoAudioTrack = descriptor.track.isoAudioTrack
            if let selector = song.isoAudioTrack {
                song.sampleRate = selector.sampleRate
                song.bitDepth = selector.bitDepth
            }
            if let trackLyrics = trackLyricsBySheet[descriptor.cuePath]?[descriptor.track.number] {
                song.lyricsFileName = trackLyrics
            }
            return song
        }
    }

    /// 独立 MV: 同目录没有同名音频的视频文件独立成曲, mvPath 指向自身
    /// (Song.isStandaloneMusicVideo)。不下载 header 解析 —— 视频的 moov
    /// 常在文件尾, 4MB 头不可靠; 时长由 MetadataBackfillService / 播放时
    /// AVPlayer 回填。
    private func scanStandaloneVideo(
        item: SynologyAPI.FileItem, ext: String, songID: String,
        nameByLowercase: [String: String],
        languageTaggedLyrics: LanguageTaggedLyricsIndex,
        folderCoverPath: String?,
        allSongs: inout ScanSongAccumulator, count: inout Int, mutationCount: inout Int, totalCount: Int,
        existing: ScanExistingSongs, pendingRootRepairs: inout Set<String>, carriesSnapshot: Bool,
        resumeState: SourceScanResumeState,
        continuation: AsyncThrowingStream<ScanUpdate, Error>.Continuation
    ) throws {
        let baseName = (item.name as NSString).deletingPathExtension
        let parentDir = (item.path as NSString).deletingLastPathComponent

        var coverRef: String?
        for coverExt in PrimuseConstants.supportedCoverExtensions {
            let songCover = baseName + ".\(coverExt)"
            if let actualName = nameByLowercase[songCover.lowercased()] {
                coverRef = (parentDir as NSString).appendingPathComponent(actualName)
                break
            }
            let nameCover = baseName + "-cover.\(coverExt)"
            if let actualName = nameByLowercase[nameCover.lowercased()] {
                coverRef = (parentDir as NSString).appendingPathComponent(actualName)
                break
            }
        }
        if coverRef == nil { coverRef = folderCoverPath }
        let lyricsRef = Self.sameNameLyricsPath(
            baseName: baseName, in: parentDir, nameByLowercase: nameByLowercase, languageTagged: languageTaggedLyrics
        )

        let priorForPath = existing[songID]
        try existing.checkCatalogFailure()
        if var old = priorForPath {
            let sizeSame = old.fileSize == item.size
            let mtimeSame = (old.lastModified != nil && item.modifiedTime != nil)
                ? abs(old.lastModified!.timeIntervalSince1970 - item.modifiedTime!.timeIntervalSince1970) < 1
                : true
            if sizeSame && mtimeSame {
                old.filePath = item.path
                if old.lastModified == nil, let remoteMtime = item.modifiedTime { old.lastModified = remoteMtime }
                if let coverRef, old.coverArtFileName != coverRef, !SourceImageCoverPrecedencePolicy.keepsEmbeddedCover(of: old, over: coverRef) { old.coverArtFileName = coverRef }
                if let lyricsRef, old.lyricsFileName != lyricsRef { old.lyricsFileName = lyricsRef }
                recordChangedSong(old, in: existing, allSongs: &allSongs, mutationCount: &mutationCount, pendingRootRepairs: &pendingRootRepairs)
                return
            }
        }

        count += 1
        continuation.yield(ScanUpdate(
            scannedCount: count, mutationCount: mutationCount, totalCount: totalCount,
            currentFile: item.name, songs: carriesSnapshot ? allSongs.songs : [], resumeState: resumeState
        ))

        let parsedTitle = MediaMetadataTextRepair.fileNameTitle(from: item.name) ?? baseName
        let parsedArtist = MediaMetadataTextRepair.fileNameArtist(from: item.name)
        var song = Song(
            id: songID, title: parsedTitle, artistName: parsedArtist, duration: 0,
            fileFormat: AudioFormat.from(fileExtension: ext) ?? .mp4, filePath: item.path,
            sourceID: sourceID, fileSize: item.size, lastModified: item.modifiedTime,
            coverArtFileName: coverRef, lyricsFileName: lyricsRef, mvPath: item.path,
            revision: SynologyFileRevisionPolicy.revision(size: item.size, modifiedDate: item.modifiedTime)
        )
        if let old = priorForPath {
            song.dateAdded = old.dateAdded
            song = SongUserMetadataPolicy.preservingUserEdits(from: old, in: song)
        }
        recordChangedSong(song, in: existing, allSongs: &allSongs, mutationCount: &mutationCount, pendingRootRepairs: &pendingRootRepairs)
        pendingMetadataInspectedSongIDs.insert(song.id)
    }

    private static func hasSameNameAudio(
        baseName: String,
        nameByLowercase: [String: String]
    ) -> Bool {
        let stemName = (baseName + ".mp4").lowercased()
        if EmbeddedMediaTrackInventory.isStemFileName(stemName), nameByLowercase[stemName] != nil { return true }
        return (PrimuseConstants.supportedAudioExtensions
            .union(PrimuseConstants.supportedStreamDescriptorExtensions)).contains {
            nameByLowercase["\(baseName).\($0)".lowercased()] != nil
        }
    }

    private func extractSTRMSong(item: SynologyAPI.FileItem) async -> Song? {
        guard item.size > 0,
              item.size <= Int64(STRMDescriptorParser.maximumByteCount),
              let data = try? await api.downloadFileHead(
                  path: item.path,
                  maxBytes: Int(clamping: item.size)
              ),
              let descriptor = try? STRMDescriptorParser.parse(data) else {
            plog("⚠️ Synology STRM descriptor skipped: \(item.name)")
            return nil
        }
        let baseName = (item.name as NSString).deletingPathExtension
        return Song(
            id: generateID(sourceID: sourceID, path: item.path),
            title: descriptor.title ?? MediaMetadataTextRepair.fileNameTitle(from: baseName) ?? baseName,
            artistName: descriptor.artist ?? MediaMetadataTextRepair.fileNameArtist(from: baseName),
            duration: descriptor.duration ?? 0,
            fileFormat: descriptor.format,
            filePath: item.path,
            sourceID: sourceID,
            fileSize: 0,
            lastModified: item.modifiedTime,
            revision: STRMRevision.songRevision(
                wrapperRevision: nil,
                wrapperSize: item.size,
                wrapperModifiedDate: item.modifiedTime,
                contentRevision: descriptor.contentRevision
            )
        )
    }

    /// 歌词比封面、MV 多一档: 同名文件都不在时, 再看 `<曲名>.<语言>.vtt`
    /// 这类带语言后缀的字幕。返回的路径同样保留清单里的原始大小写。
    private static func sameNameLyricsPath(
        baseName: String,
        in parentDir: String,
        nameByLowercase: [String: String],
        languageTagged: LanguageTaggedLyricsIndex
    ) -> String? {
        if let exact = sameNameSidecarPath(
            baseName: baseName,
            extensions: PrimuseConstants.readableLyricsExtensions,
            in: parentDir,
            nameByLowercase: nameByLowercase
        ) {
            return exact
        }
        guard let tagged = languageTagged.bestMatch(baseName: baseName) else { return nil }
        return (parentDir as NSString).appendingPathComponent(tagged)
    }

    private static func sameNameSidecarPath(
        baseName: String,
        extensions: [String],
        in parentDir: String,
        nameByLowercase: [String: String]
    ) -> String? {
        for ext in extensions {
            let key = "\(baseName).\(ext)".lowercased()
            if let actualName = nameByLowercase[key], !EmbeddedMediaTrackInventory.isStemFileName(actualName) {
                return (parentDir as NSString).appendingPathComponent(actualName)
            }
        }
        return nil
    }

    private static func isSameNameMusicVideoSidecar(_ path: String?, baseName: String, in parentDir: String) -> Bool {
        guard let path, path.contains("://") == false else { return false }
        let nsPath = path as NSString
        guard nsPath.deletingLastPathComponent == parentDir else { return false }
        let fileName = nsPath.lastPathComponent as NSString
        let existingBase = fileName.deletingPathExtension
        let existingExt = fileName.pathExtension.lowercased()
        return existingBase.caseInsensitiveCompare(baseName) == .orderedSame
            && PrimuseConstants.supportedMusicVideoExtensions.contains(existingExt)
    }

    /// Download a bounded file prefix and extract metadata without creating a
    /// per-song temporary file. MP3 starts at 256 KB and expands for a declared
    /// large ID3 tag; other containers retain the historical 4 MB read because
    /// their cover art/container atoms may occur later. Every format remains
    /// hard-bounded at 4 MB.
    private func extractSongMetadata(item: SynologyAPI.FileItem, ext: String) async -> Song {
        var format = AudioFormat.from(fileExtension: ext) ?? .mp3
        let songID = generateID(sourceID: sourceID, path: item.path)
        let parentDir = (item.path as NSString).deletingLastPathComponent
        let albumFromPath = (parentDir as NSString).lastPathComponent

        // Start with the shared filename policy, then prefer a valid embedded
        // title when present. This matches MetadataBackfillService's migration
        // rule and lets this full-metadata scan acknowledge the title check.
        let fileBaseName = (item.name as NSString).deletingPathExtension
        let parsedTitle = MediaMetadataTextRepair.fileNameTitle(from: item.name) ?? fileBaseName
        let parsedArtist = MediaMetadataTextRepair.fileNameArtist(from: item.name)

        // Don't use generic folder names as album title
        let genericFolders: Set<String> = ["music", "音乐", "Music", "songs", "Songs", "audio", "Audio", "media", "Media", "downloads", "Downloads"]

        var title = parsedTitle
        var artist = parsedArtist
        var sourceArtistNames: [String]?
        var album: String? = genericFolders.contains(albumFromPath) ? nil : albumFromPath
        var albumArtist: String?
        var trackNumber: Int?
        var duration: TimeInterval = 0
        var year: Int?
        var genre: String?
        var sampleRate: Int?
        var bitRate: Int?
        var bitDepth: Int?
        var audioCodec: AudioFormat?
        var effectiveBitDepth: Int?
        var coverArtFileName: String?
        var lyricsFileName: String?
        var embeddedCoverData: Data?
        var embeddedLyricsText: String?
        var contentMetadata: SongContentMetadata?
        var replayGainTrackGain: Double?
        var replayGainTrackPeak: Double?
        var replayGainAlbumGain: Double?
        var replayGainAlbumPeak: Double?

        // Download and parse one song at a time. SynologyScanner is an actor;
        // this await chain deliberately stays serial even when several source
        // scans or the three-worker metadata backfill are active elsewhere.
        do {
            let readSize = RemoteMetadataReadPolicy.initialReadSize(
                fileSize: item.size,
                fileExtension: ext
            )
            guard readSize > 0 else {
                return makeSong(id: songID, title: title, artist: artist, album: album,
                               sourceArtistNames: sourceArtistNames,
                               albumArtist: albumArtist,
                               trackNumber: trackNumber, duration: duration, format: format,
                               path: item.path, size: item.size, year: year, genre: genre,
                               sampleRate: sampleRate, bitRate: bitRate, bitDepth: bitDepth,
                               coverArtFileName: nil)
            }

            var data = try await api.downloadFileHead(path: item.path, maxBytes: readSize)
            if ext == "wav", FFmpegAudioDecoder.dataContainsDTSSync(data) {
                format = .dts
            }

            var embedded = await FileMetadataReader.read(from: data, fileExtension: ext)
            let metadataInsufficient = Self.metadataNeedsLargerPrefix(embedded, fileExtension: ext)
            if let expandedSize = RemoteMetadataReadPolicy.expandedReadSize(
                fileSize: item.size,
                currentByteCount: data.count,
                declaredID3ByteCount: FileMetadataReader.id3TagByteCount(in: data),
                metadataInsufficient: metadataInsufficient
            ) {
                data = try await api.downloadFileHead(path: item.path, maxBytes: expandedSize)
                if ext == "wav", FFmpegAudioDecoder.dataContainsDTSSync(data) {
                    format = .dts
                }
                embedded = await FileMetadataReader.read(from: data, fileExtension: ext)
            }

            let needsContainerTail = !(embedded.duration?.isFinite == true && (embedded.duration ?? 0) > 0)
                && Self.isoBaseMediaExtensions.contains(ext.lowercased())
                && item.size > Int64(data.count)
            if needsContainerTail {
                for tailSize in RemoteMetadataReadPolicy.containerTailReadSizes(fileSize: item.size) {
                    let offset = max(0, item.size - Int64(tailSize))
                    guard let tail = try? await api.downloadFileRange(
                        path: item.path,
                        offset: offset,
                        length: tailSize
                    ), !tail.isEmpty else {
                        continue
                    }
                    if let tailMetadata = await FileMetadataReader.readISOBaseMediaMetadata(
                        head: data,
                        tail: tail,
                        fileExtension: ext
                    ) {
                        embedded.fillMissing(from: tailMetadata)
                        if embedded.duration?.isFinite == true, (embedded.duration ?? 0) > 0 {
                            break
                        }
                    }
                }
            }

            if embedded.contentMetadata?.embeddedMediaTracks == nil, EmbeddedMediaTrackInventory.supports(fileExtension: ext) {
                let api = self.api
                let path = item.path
                let fetch: @Sendable (Int64, Int64) async throws -> Data = { offset, count in
                    try await SpeculativeRangeRead.withBoundedResponses(requestedLength: count) {
                        try await api.downloadFileRange(path: path, offset: offset, length: Int(count))
                    }
                }
                embedded.includeMediaTracks(try? await EmbeddedMediaTrackInventory.inspect(head: data, fileSize: item.size, fileExtension: ext, fetch: fetch))
            }
            contentMetadata = embedded.contentMetadata
            if let value = embedded.artist?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                artist = embedded.artist
                sourceArtistNames = embedded.sourceArtistNames
            }
            if let embeddedTitle = MediaMetadataTextRepair.repaired(embedded.title) {
                title = embeddedTitle
            }
            if let value = embedded.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                album = embedded.albumTitle
            }
            albumArtist = MediaMetadataTextRepair.repaired(embedded.albumArtist)
            trackNumber = embedded.trackNumber
            year = embedded.year
            genre = embedded.genre
            sampleRate = embedded.sampleRate
            bitRate = embedded.bitRate
            bitDepth = embedded.bitDepth
            audioCodec = embedded.audioCodec
            effectiveBitDepth = embedded.effectiveBitDepth
            embeddedCoverData = embedded.coverArtData
            embeddedLyricsText = embedded.lyricsText
            replayGainTrackGain = embedded.replayGainTrackGain
            replayGainTrackPeak = embedded.replayGainTrackPeak
            replayGainAlbumGain = embedded.replayGainAlbumGain
            replayGainAlbumPeak = embedded.replayGainAlbumPeak
            if let parsedDuration = embedded.duration,
               parsedDuration.isFinite, parsedDuration > 0 {
                duration = parsedDuration
            }

            if format == .mp3 {
                duration = RemoteMetadataReadPolicy.correctedMP3Duration(
                    parsed: duration,
                    fileSize: item.size,
                    bitRateKbps: bitRate,
                    providedByteCount: data.count,
                    leadingMetadataByteCount: FileMetadataReader.id3TagByteCount(in: data) ?? 0
                )
            }
            // 裸 ADTS AAC 没有总帧数: 按首段完整帧的平均帧长和文件大小折算。
            if format == .aac,
               let adts = ADTSStreamParser.duration(head: data, fileSize: item.size) {
                duration = adts.duration
            }

            // A bounded prefix cannot expose a raw DTS stream's total frame
            // count. Use its verified core extension plus complete byte count;
            // DTS-HD remains unresolved until a complete-file read.
            if duration == 0, format == .dts {
                duration = AudioDurationPolicy.provisionalStandaloneDTSDuration(
                    fileSize: item.size,
                    bitRateKbps: bitRate,
                    fileExtension: ext
                ) ?? 0
            } else if duration == 0, let br = bitRate, br > 0 {
                duration = Double(item.size) * 8.0 / Double(br * 1000)
            }

            if format == .flac, bitRate == nil, duration > 0, item.size > 0 {
                bitRate = Int((Double(item.size) * 8.0 / duration / 1000.0).rounded())
            }

            // Last resort: estimate from file size using a format-aware
            // bitrate. Raw DTS is commonly 1,536 kbps; treating it like the
            // generic 192 kbps fallback inflates its duration by exactly 8x.
            if duration == 0 && item.size > 0 && format != .dts {
                duration = AudioDurationPolicy.fallbackEstimate(
                    fileSize: item.size,
                    format: format
                )
            }

        } catch {
            // Metadata extraction failed — still estimate duration from file size
            if duration == 0 && item.size > 0 {
                if format == .dts {
                    duration = AudioDurationPolicy.provisionalStandaloneDTSDuration(
                        fileSize: item.size,
                        bitRateKbps: bitRate,
                        fileExtension: ext
                    ) ?? 0
                } else {
                    duration = AudioDurationPolicy.fallbackEstimate(
                        fileSize: item.size,
                        format: format
                    )
                }
            }
        }

        // Store embedded cover art and lyrics to asset store
        if let data = embeddedCoverData {
            coverArtFileName = await MetadataAssetStore.shared.storeCover(data, for: songID)
            plog("💾 Stored cover: \(coverArtFileName ?? "nil") for \(title)")
        }
        if let text = embeddedLyricsText {
            let lyrics = LyricsParser.parseText(text)
            if !lyrics.isEmpty {
                lyricsFileName = await MetadataAssetStore.shared.storeLyrics(lyrics, for: songID)
                plog("💾 Stored lyrics: \(lyricsFileName ?? "nil") for \(title)")
            }
        }
        plog("📦 Song built: \(title) | cover=\(coverArtFileName ?? "nil") | lyrics=\(lyricsFileName ?? "nil")")

        return makeSong(id: songID, title: title, artist: artist, album: album,
                        sourceArtistNames: sourceArtistNames,
                        albumArtist: albumArtist,
                        trackNumber: trackNumber, duration: duration, format: format,
                        path: item.path, size: item.size, year: year, genre: genre,
                        sampleRate: sampleRate, bitRate: bitRate, bitDepth: bitDepth,
                        coverArtFileName: coverArtFileName, lyricsFileName: lyricsFileName,
                        replayGainTrackGain: replayGainTrackGain,
                        replayGainTrackPeak: replayGainTrackPeak,
                        replayGainAlbumGain: replayGainAlbumGain,
                        replayGainAlbumPeak: replayGainAlbumPeak,
                        audioCodec: audioCodec,
                        effectiveBitDepth: effectiveBitDepth, contentMetadata: contentMetadata)
    }

    private func makeSong(
        id: String, title: String, artist: String?, album: String?,
        sourceArtistNames: [String]? = nil, albumArtist: String?,
        trackNumber: Int?, duration: TimeInterval, format: AudioFormat,
        path: String, size: Int64, year: Int?, genre: String?,
        sampleRate: Int?, bitRate: Int?, bitDepth: Int?,
        coverArtFileName: String?, lyricsFileName: String? = nil,
        replayGainTrackGain: Double? = nil,
        replayGainTrackPeak: Double? = nil,
        replayGainAlbumGain: Double? = nil,
        replayGainAlbumPeak: Double? = nil,
        audioCodec: AudioFormat? = nil,
        effectiveBitDepth: Int? = nil, contentMetadata: SongContentMetadata? = nil
    ) -> Song {
        let artistID = artist.map { generateID(sourceID: "", path: $0.lowercased()) }
        let resolvedAlbumArtist = AlbumGroupingPolicy.resolvedAlbumArtistName(
            albumArtistName: albumArtist,
            trackArtistName: artist
        )
        let albumID: String? = if let a = album, let ar = resolvedAlbumArtist {
            generateID(sourceID: "", path: "\(ar.lowercased()):\(a.lowercased())")
        } else { nil }

        return Song(
            id: id, title: title, albumID: albumID, artistID: artistID,
            albumTitle: album, artistName: artist,
            sourceArtistNames: sourceArtistNames,
            albumArtistName: resolvedAlbumArtist,
            trackNumber: trackNumber, duration: duration,
            fileFormat: format, filePath: path, sourceID: sourceID,
            fileSize: size, bitRate: bitRate, sampleRate: sampleRate,
            bitDepth: bitDepth, genre: genre, year: year,
            dateAdded: Date(),
            coverArtFileName: coverArtFileName,
            lyricsFileName: lyricsFileName,
            replayGainTrackGain: replayGainTrackGain,
            replayGainTrackPeak: replayGainTrackPeak,
            replayGainAlbumGain: replayGainAlbumGain,
            replayGainAlbumPeak: replayGainAlbumPeak,
            audioCodec: ContainerAudioCodecPolicy.storedCodec(audioCodec, container: format),
            effectiveBitDepth: effectiveBitDepth, contentMetadata: contentMetadata
        )
    }

    private static func metadataNeedsLargerPrefix(
        _ metadata: FileMetadataReader.Metadata,
        fileExtension: String
    ) -> Bool {
        let durationMissing = !(metadata.duration?.isFinite == true && (metadata.duration ?? 0) > 0)
        let containerMayNeedMoreHeader = ["m4a", "m4b", "m4r", "alac", "mp4", "m4v", "mov"]
            .contains(fileExtension.lowercased())
            && durationMissing
        let hasAnyMetadata = !durationMissing
            || metadata.sampleRate != nil
            || metadata.bitRate != nil
            || metadata.title?.isEmpty == false
            || metadata.artist?.isEmpty == false
            || metadata.albumTitle?.isEmpty == false
            || metadata.coverArtData != nil
            || metadata.lyricsText?.isEmpty == false
        return containerMayNeedMoreHeader || !hasAnyMetadata
    }

    /// Download .lrc file from NAS, parse it, store to MetadataAssetStore
    private func downloadAndParseLrc(path: String, songID: String) async -> String? {
        do {
            let data = try await api.downloadFileHead(path: path, maxBytes: 512 * 1024) // .lrc files are small
            guard let text = LyricsParser.decodeText(data, label: (path as NSString).lastPathComponent) else {
                return nil
            }

            // Parse LRC format: [mm:ss.xx]text
            var lines: [LyricLine] = []
            for raw in text.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("[") else { continue }

                // Extract all timestamps and text
                var timestamps: [TimeInterval] = []
                var remaining = line[line.startIndex...]

                while remaining.hasPrefix("[") {
                    guard let closeBracket = remaining.firstIndex(of: "]") else { break }
                    let tag = remaining[remaining.index(after: remaining.startIndex)..<closeBracket]

                    // Parse mm:ss.xx or mm:ss
                    let parts = tag.split(separator: ":")
                    if parts.count == 2,
                       let minutes = Double(parts[0]),
                       let seconds = Double(parts[1].replacingOccurrences(of: ",", with: ".")) {
                        timestamps.append(minutes * 60 + seconds)
                    }

                    remaining = remaining[remaining.index(after: closeBracket)...]
                }

                let text = String(remaining).trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { continue }

                for ts in timestamps {
                    lines.append(LyricLine(timestamp: ts, text: text))
                }
            }

            guard !lines.isEmpty else { return nil }

            // Sort by timestamp
            lines.sort { $0.timestamp < $1.timestamp }

            // Store to MetadataAssetStore
            return await MetadataAssetStore.shared.storeLyrics(lines, for: songID)
        } catch {
            return nil
        }
    }

    private func generateID(sourceID: String, path: String) -> String {
        let hash = SHA256.hash(data: Data("\(sourceID):\(path)".utf8))
        return hash.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// 分碟子文件夹继承的专辑文件夹封面。这一轮扫过上一层就用记下的; 续扫直接从分碟子文件夹
    /// 开始、还没扫到上一层时列一次上一层。
    private func albumFolderCover(ofDiscFolderParent parent: String) async -> String? {
        if let known = folderCoversByDirectory[parent] { return known }
        guard let items = try? await api.listDirectory(path: parent) else { return nil }
        let nameByLowercase = Dictionary(
            items.map { ($0.name.lowercased(), $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        var cover: String?
        outer: for name in PrimuseConstants.folderCoverNames {
            for ext in PrimuseConstants.supportedCoverExtensions {
                if let actualName = nameByLowercase["\(name).\(ext)".lowercased()] {
                    cover = (parent as NSString).appendingPathComponent(actualName)
                    break outer
                }
            }
        }
        if cover == nil,
           let named = FolderCoverNamePolicy.namedCover(
               among: items.filter { !$0.isDirectory }.map(\.name),
               folderName: (parent as NSString).lastPathComponent
           ) {
            cover = (parent as NSString).appendingPathComponent(named)
        }
        folderCoversByDirectory[parent] = .some(cover)
        return cover
    }

    private nonisolated static func isGenericMusicDirectory(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return ["music", "音乐", "songs", "audio", "media", "downloads"].contains(name)
    }

    /// Remove child directories when a parent directory is already in the list.
    /// e.g. ["/test", "/test/music"] → ["/test"] (parent already covers child via recursion)
    static func deduplicateDirectories(_ directories: [String]) -> [String] {
        let sorted = directories.sorted()
        var result: [String] = []
        for dir in sorted {
            let isChildOfExisting = result.contains { parent in
                dir.hasPrefix(parent.hasSuffix("/") ? parent : parent + "/")
            }
            if !isChildOfExisting {
                result.append(dir)
            }
        }
        return result
    }
}
