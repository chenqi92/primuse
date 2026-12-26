import Foundation
import PrimuseKit

extension LibrarySnapshotSync {
    // MARK: - Streaming Payload Preparation, Transaction & Recovery

    static var tvTransactionDirectory: URL {
        shared.directory.appendingPathComponent("snapshot-transaction", isDirectory: true)
    }

    static var tvPendingImportURL: URL {
        shared.directory.appendingPathComponent("tv-pending-library-import.json")
    }

    @discardableResult
    static func recoverTVSnapshot(directory: URL? = nil) throws -> Bool {
        let root = directory ?? shared.directory
        let pendingURL = root.appendingPathComponent("tv-pending-library-import.json")
        try SnapshotFileTransaction(directory: root.appendingPathComponent("snapshot-transaction")).recover()
        guard FileManager.default.fileExists(atPath: pendingURL.path) else { return false }
        let pending = try Data(contentsOf: pendingURL, options: .mappedIfSafe)
        guard isValidSnapshotDataStreaming(pending) else { throw CocoaError(.fileReadCorruptFile) }
        let expectedImportID = MusicLibrary.snapshotImportID(for: pending)

        let catalogURL = root.appendingPathComponent("library-catalog.sqlite")
        if FileManager.default.fileExists(atPath: catalogURL.path),
           let catalog = try? LibraryCatalog(path: catalogURL.path),
           (try? catalog.mirrorMetadata(catalogLastSnapshotImportIDKey)) == expectedImportID {
            try? finishTVSnapshotImport(directory: root)
            return false
        }

        try pending.write(to: root.appendingPathComponent("library-cache.json"), options: .atomic)
        return true
    }

    static func finishTVSnapshotImport(directory: URL? = nil) throws {
        let pendingURL = directory?.appendingPathComponent("tv-pending-library-import.json") ?? tvPendingImportURL
        if FileManager.default.fileExists(atPath: pendingURL.path) {
            try FileManager.default.removeItem(at: pendingURL)
        }
    }

    func installTVPayload(
        _ payload: LANSyncPayload,
        credentialReference: Data?,
        fromCloud: Bool = false,
        preservingSongs: [Song] = [],
        preservingCatalogURL: URL? = nil,
        preservingSourceIDs: Set<String> = [],
        localSources: [MusicSource]? = nil,
        destinationDirectory: URL? = nil,
        pageSize: Int = snapshotReceivePageSize,
        fileWriter: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) -> Bool {
        guard let baseline = readTVPayloadInstallBaseline(
            localSources: localSources,
            destinationDirectory: destinationDirectory
        ),
        let plan = prepareTVPayloadInstall(
            payload,
            credentialReference: credentialReference,
            fromCloud: fromCloud,
            preservingSongs: preservingSongs,
            preservingCatalogURL: preservingCatalogURL,
            preservingSourceIDs: preservingSourceIDs,
            localSources: localSources,
            existingLibraryData: baseline.existingLibraryData,
            existingSourcesData: baseline.existingSourcesData,
            hasExistingRadioStations: baseline.hasExistingRadioStations,
            destinationDirectory: destinationDirectory,
            pageSize: pageSize
        ) else { return false }
        return applyTVPayloadInstall(
            plan.files,
            destinationDirectory: destinationDirectory,
            fileWriter: fileWriter
        )
    }

    struct TVPayloadInstallBaseline: Sendable {
        let existingLibraryData: Data?
        let existingSourcesData: Data?
        let libraryIdentity: SnapshotFileIdentity?
        let sourcesIdentity: SnapshotFileIdentity?
        let hasExistingRadioStations: Bool
    }

    struct TVPayloadInstallPlan: Sendable {
        let files: [URL: Data]
        let radioStationsToMerge: Data?
        let replacesRadioStations: Bool
        /// 快照里的歌曲 id → 这台设备的 id,只含两边不同的;播放记录、队列照它认歌。
        // crash-pattern: allow song-id-collection-property 一次安装内的对照表,只含两边 id 不同的歌,装完随计划一起放掉
        var replacedSongIDs: [String: String] = [:]
        /// 上面那些里,这份快照带来了歌词的。
        // crash-pattern: allow song-id-collection-property 上面那张表里快照带了歌词的部分,歌词总量有上限
        var replacedLyricsSongIDs: [String: String] = [:]
    }

    nonisolated func hasTVRadioStations(destinationDirectory: URL? = nil) -> Bool {
        FileManager.default.fileExists(
            atPath: (destinationDirectory ?? directory).appendingPathComponent("radio-stations.json").path
        )
    }

    private nonisolated static func radioStationsInstall(
        _ payload: LANSyncPayload,
        into files: inout [URL: Data],
        root: URL,
        hasExistingRadioStations: Bool
    ) -> (radioStationsToMerge: Data?, replacesRadioStations: Bool)? {
        guard let gz = payload.radioStationsGz else { return (nil, false) }
        guard let raw = gunzip(gz, maxOutputBytes: maxRadioStationsRawBytes),
              radioStations(from: raw) != nil else { return nil }
        if hasExistingRadioStations { return (raw, false) }
        files[root.appendingPathComponent("radio-stations.json")] = raw
        return (nil, true)
    }

    private nonisolated static func snapshotFileIdentity(at url: URL) -> SnapshotFileIdentity? {
        fileIdentity(at: url).map {
            SnapshotFileIdentity(
                size: $0.size,
                modificationNanoseconds: $0.modificationNanoseconds,
                fileNumber: $0.fileNumber,
                auxiliaryIdentity: $0.auxiliaryIdentity
            )
        }
    }

    nonisolated func readTVPayloadInstallBaseline(
        localSources: [MusicSource]? = nil,
        destinationDirectory: URL? = nil
    ) -> TVPayloadInstallBaseline? {
        do {
            let root = destinationDirectory ?? directory
            let sourceDestination = root.appendingPathComponent("sources.json")
            let libraryDestination = root.appendingPathComponent("library-cache.json")
            let identity = Self.snapshotFileIdentity(at: libraryDestination)
            let sourcesIdentity = Self.snapshotFileIdentity(at: sourceDestination)
            var sourcesData: Data?
            if localSources == nil, FileManager.default.fileExists(atPath: sourceDestination.path) {
                sourcesData = try Data(contentsOf: sourceDestination, options: .mappedIfSafe)
            }
            var libraryData: Data?
            if FileManager.default.fileExists(atPath: libraryDestination.path) {
                libraryData = try Self.persistedSmallStateSnapshotData(at: libraryDestination)
            }
            return TVPayloadInstallBaseline(
                existingLibraryData: libraryData,
                existingSourcesData: sourcesData,
                libraryIdentity: identity,
                sourcesIdentity: sourcesIdentity,
                hasExistingRadioStations: hasTVRadioStations(destinationDirectory: destinationDirectory)
            )
        } catch {
            plog("TV snapshot transaction failed: \(error.localizedDescription)")
            return nil
        }
    }

    nonisolated func currentTVLibraryIdentity(destinationDirectory: URL? = nil) -> SnapshotFileIdentity? {
        Self.snapshotFileIdentity(at: (destinationDirectory ?? directory).appendingPathComponent("library-cache.json"))
    }

    nonisolated func currentTVSourcesIdentity(destinationDirectory: URL? = nil) -> SnapshotFileIdentity? {
        Self.snapshotFileIdentity(at: (destinationDirectory ?? directory).appendingPathComponent("sources.json"))
    }

    /// Streams incoming `"songs"` page-by-page to validate rows, enforce LAN/Cloud source admission,
    /// reconcile small user state, and append retained local songs without materializing `[Song]`.
    /// `excludedSourceIDs`: sources the TV keeps in its list but whose songs it cleared on this device
    /// (recently deleted, then cleared). Their songs are dropped from LAN and Cloud payloads alike.
    /// A row for a file this device scanned itself, sent under the sender's id, is not written a second time:
    /// the own row stays and everything in the snapshot that names the sender's id is renamed.
    nonisolated func prepareTVPayloadInstall(
        _ payload: LANSyncPayload,
        credentialReference: Data?,
        fromCloud: Bool = false,
        excludedSourceIDs: Set<String> = [],
        preservingSongs: [Song] = [],
        preservingCatalogURL: URL? = nil,
        preservingSourceIDs: Set<String> = [],
        localSources: [MusicSource]? = nil,
        existingLibraryData: Data? = nil,
        existingSourcesData: Data? = nil,
        hasExistingRadioStations: Bool,
        destinationDirectory: URL? = nil,
        pageSize: Int = snapshotReceivePageSize
    ) -> TVPayloadInstallPlan? {
        do {
            let root = destinationDirectory ?? directory
            let sourceDestination = root.appendingPathComponent("sources.json")
            let decoder = Self.makeSnapshotDecoder()
            let encoder = Self.makeSnapshotEncoder()
            let localSourceData: Data?
            if let localSources {
                localSourceData = try encoder.encode(localSources)
            } else if let existingSourcesData {
                _ = try decoder.decode([MusicSource].self, from: existingSourcesData)
                localSourceData = existingSourcesData
            } else {
                localSourceData = nil
            }
            let keepsExistingSources = !fromCloud && payload.keepsExistingSources == true
            let incomingRaw: Data
            if let rawLibraryData = payload.rawLibraryData {
                guard rawLibraryData.count <= Self.maxLibraryRawBytes else { return nil }
                incomingRaw = rawLibraryData
            } else if let libraryGz = payload.libraryGz,
                      let decompressed = Self.gunzipToMappedData(libraryGz, maxOutputBytes: Self.maxLibraryRawBytes) {
                incomingRaw = decompressed
            } else {
                return nil
            }
            let mergedSourcesData: Data?
            let knownSources: [MusicSource]
            if keepsExistingSources {
                mergedSourcesData = nil
                knownSources = try localSourceData.map { try decoder.decode([MusicSource].self, from: $0) } ?? []
            } else {
                guard let sourcesGz = payload.sourcesGz,
                      let sourceData = Self.gunzip(sourcesGz, maxOutputBytes: Self.maxSourcesRawBytes),
                      let merged = mergeSourcesJSON(
                          localData: localSourceData,
                          incomingData: sourceData,
                          pinnedLocalSourceIDs: Self.deviceSettings(in: root).optedOutSourceIDs
                      ) else { return nil }
                mergedSourcesData = merged.data
                knownSources = try decoder.decode([MusicSource].self, from: merged.data)
            }
            let admittedSourceIDs = Set(knownSources.map(\.id)).subtracting(excludedSourceIDs)
            let incomingReader = try TopLevelJSONArrayReader(data: incomingRaw, key: "songs")
            var incomingHead = try decoder.decode(MusicLibrary.Snapshot.self, from: incomingReader.objectWithEmptyArray())

            let effectivePageSize = max(1, pageSize)
            let catalogForPreserved: LibraryCatalog?
            if !preservingSourceIDs.isEmpty,
               let preservingCatalogURL,
               FileManager.default.fileExists(atPath: preservingCatalogURL.path) {
                catalogForPreserved = try? LibraryCatalog(path: preservingCatalogURL.path)
            } else {
                catalogForPreserved = nil
            }

            var preservedIDs = Set(preservingSongs.lazy.map(\.id))
            var ownSourceIDs = Set(preservingSongs.lazy.map(\.sourceID))
            if let catalogForPreserved {
                for sourceID in preservingSourceIDs.sorted() {
                    try catalogForPreserved.forEachSongIdentity(.source(sourceID)) { _, songID, _ in
                        preservedIDs.insert(songID)
                        return true
                    }
                }
                ownSourceIDs.formUnion(preservingSourceIDs)
            }
            var matcher = TVSnapshotSongIDMatcher(
                sourceTypes: Dictionary(knownSources.map { ($0.id, $0.type) }, uniquingKeysWith: { first, _ in first }),
                ownSourceIDs: ownSourceIDs
            )

            // 只跟踪与本机保留曲目相交的 ID,不再为整库建三份全量 Set<String>。
            var preservedInIncoming = Set<String>()
            var preservedKeptIncoming = Set<String>()
            var droppedIncoming = false
            var pages = incomingReader.pages(maximumCount: effectivePageSize)
            while true {
                enum PageStep { case more, done, rejected }
                let step: PageStep = try autoreleasepool {
                    guard let pageData = try pages.next() else { return .done }
                    let decoded = try decoder.decode([Song].self, from: pageData)
                    for song in decoded {
                        let isPreserved = preservedIDs.contains(song.id)
                        if isPreserved { preservedInIncoming.insert(song.id) }
                        if admittedSourceIDs.contains(song.sourceID) {
                            if isPreserved { preservedKeptIncoming.insert(song.id) }
                            matcher.note(song) { preservedIDs.contains($0) }
                        } else if !fromCloud, !keepsExistingSources, !excludedSourceIDs.contains(song.sourceID) {
                            return .rejected
                        } else {
                            droppedIncoming = true
                        }
                    }
                    return .more
                }
                switch step {
                case .more: continue
                case .done: break
                case .rejected: return nil
                }
                break
            }

            var hasRetainedToAppend = preservingSongs.contains {
                !preservedKeptIncoming.contains($0.id) && admittedSourceIDs.contains($0.sourceID)
            }
            if matcher.awaitsFiles { for song in preservingSongs { matcher.match(own: song) } }
            if let catalogForPreserved {
                for sourceID in preservingSourceIDs.sorted() {
                    try catalogForPreserved.forEachSongIdentity(.source(sourceID)) { _, songID, _ in
                        if !preservedKeptIncoming.contains(songID), admittedSourceIDs.contains(sourceID) {
                            hasRetainedToAppend = true
                        }
                        return !hasRetainedToAppend
                    }
                    guard matcher.awaitsFiles else { continue }
                    try catalogForPreserved.forEachSongBatchInSource(sourceID, batchSize: effectivePageSize) { batch in
                        for song in batch { matcher.match(own: song) }
                        return matcher.awaitsFiles
                    }
                }
            }
            let replacedSongIDs = matcher.replacements
            Self.renameSongIDs(in: &incomingHead, replacedSongIDs)

            if let existingLibraryData {
                let existingReader = try TopLevelJSONArrayReader(data: existingLibraryData, key: "songs")
                var existingHead = try decoder.decode(
                    MusicLibrary.Snapshot.self,
                    from: existingReader.objectWithEmptyArray()
                )
                Self.renameSongIDs(in: &existingHead, replacedSongIDs)
                Self.mergingSnapshotHeadUserState(
                    local: existingHead,
                    into: &incomingHead,
                    locallyRetainedSongIDs: preservedIDs.subtracting(preservedInIncoming).subtracting(replacedSongIDs.values)
                )
            }

            let finalLibraryData: Data
            if droppedIncoming || hasRetainedToAppend || !replacedSongIDs.isEmpty {
                // 小状态已经定了,前半、歌、后半一遍写成;不先攒一份歌再整份抄一遍。
                let envelope = try Self.snapshotEnvelope(head: incomingHead, encoder: encoder)
                let songOutput = LibraryCatalogExportOutput(head: envelope.prefix)
                let replacementTargets = Set(replacedSongIDs.values)
                var writtenReplacementTargets = Set<String>()
                var appendedRetainedIDs = preservedKeptIncoming
                var hasWrittenSong = false
                var rewritePages = incomingReader.pages(maximumCount: effectivePageSize)
                while true {
                    let hasMore: Bool = try autoreleasepool {
                        guard let pageData = try rewritePages.next() else { return false }
                        let decoded = try decoder.decode([Song].self, from: pageData)
                        let kept = decoded.compactMap { song -> Song? in
                            guard admittedSourceIDs.contains(song.sourceID) else { return nil }
                            if let id = replacedSongIDs[song.id] {
                                // 本机扫到的那一行随后接上;来的这份不再写一遍。
                                guard !preservedIDs.contains(id), writtenReplacementTargets.insert(id).inserted else { return nil }
                                var renamed = song
                                renamed.id = id
                                return renamed
                            }
                            if replacementTargets.contains(song.id) {
                                guard writtenReplacementTargets.insert(song.id).inserted else { return nil }
                            }
                            return song
                        }
                        try Self.appendEncodedSongPage(
                            kept,
                            to: songOutput,
                            hasWrittenAny: &hasWrittenSong,
                            encoder: encoder
                        )
                        return true
                    }
                    if !hasMore { break }
                }

                if !preservingSongs.isEmpty {
                    var start = 0
                    while start < preservingSongs.count {
                        let end = min(preservingSongs.count, start + effectivePageSize)
                        try autoreleasepool {
                            let retainedSlice = preservingSongs[start..<end].filter {
                                admittedSourceIDs.contains($0.sourceID) && appendedRetainedIDs.insert($0.id).inserted
                            }
                            try Self.appendEncodedSongPage(
                                retainedSlice,
                                to: songOutput,
                                hasWrittenAny: &hasWrittenSong,
                                encoder: encoder
                            )
                        }
                        start = end
                    }
                }
                if let catalogForPreserved {
                    for sourceID in preservingSourceIDs.sorted() where admittedSourceIDs.contains(sourceID) {
                        try catalogForPreserved.forEachSongBatchInSource(sourceID, batchSize: effectivePageSize) { batch in
                            try autoreleasepool {
                                let retainedBatch = batch.filter { appendedRetainedIDs.insert($0.id).inserted }
                                try Self.appendEncodedSongPage(
                                    retainedBatch,
                                    to: songOutput,
                                    hasWrittenAny: &hasWrittenSong,
                                    encoder: encoder
                                )
                            }
                            return true
                        }
                    }
                }

                songOutput.append(envelope.suffix)
                finalLibraryData = try songOutput.finish()
            } else if existingLibraryData != nil {
                let innerStart = incomingReader.arrayRange.lowerBound + 1
                let innerEnd = incomingReader.arrayRange.upperBound - 1
                guard let spliced = try Self.spliceSnapshotHeadWithSongBytes(
                    head: incomingHead,
                    songBytes: innerStart < innerEnd ? incomingRaw[innerStart..<innerEnd] : Data(),
                    encoder: encoder
                ) else { return nil }
                finalLibraryData = spliced
            } else {
                finalLibraryData = incomingRaw
            }

            var files: [URL: Data] = [
                root.appendingPathComponent("library-cache.json"): finalLibraryData,
                root.appendingPathComponent("tv-pending-library-import.json"): finalLibraryData,
            ]
            if let mergedSourcesData {
                files[sourceDestination] = mergedSourcesData
            }
            if let credentialReference {
                files[root.appendingPathComponent("paired-credential-reference.json")] = credentialReference
            }
            guard let radio = Self.radioStationsInstall(
                payload,
                into: &files,
                root: root,
                hasExistingRadioStations: hasExistingRadioStations
            ) else { return nil }
            var replacedLyricsSongIDs: [String: String] = [:]
            if let gz = payload.lyricsGz {
                guard let raw = Self.gunzip(gz, maxOutputBytes: Self.maxLyricsBlobRawBytes) else { return nil }
                let lyrics = try JSONDecoder().decode([String: String].self, from: raw)
                replacedLyricsSongIDs = replacedSongIDs.filter {
                    lyrics[MetadataAssetStore.shared.expectedLyricsFileName(for: $0.key)] != nil
                }
                for (name, encoded) in lyrics {
                    guard Self.isSafeLyricsFileName(name),
                          let destination = Self.safeChildURL(
                              in: destinationDirectory?.appendingPathComponent("lyrics")
                                  ?? MetadataAssetStore.shared.lyricsDirectoryURL,
                              fileName: name
                          ),
                          let bytes = Data(base64Encoded: encoded),
                          bytes.count <= Self.maxSingleLyricsFileBytes else { return nil }
                    // 每份快照都带着同样的歌词,没变的不重写。
                    if (try? Data(contentsOf: destination, options: .mappedIfSafe)) == bytes { continue }
                    files[destination] = bytes
                }
            }
            return TVPayloadInstallPlan(
                files: files,
                radioStationsToMerge: radio.radioStationsToMerge,
                replacesRadioStations: radio.replacesRadioStations,
                replacedSongIDs: replacedSongIDs,
                replacedLyricsSongIDs: replacedLyricsSongIDs
            )
        } catch {
            plog("TV snapshot transaction failed: \(error.localizedDescription)")
            return nil
        }
    }

    nonisolated func prepareTVSourcesInstall(
        _ payload: LANSyncPayload,
        credentialReference: Data?,
        localSources: [MusicSource],
        hasExistingRadioStations: Bool,
        destinationDirectory: URL? = nil
    ) -> TVPayloadInstallPlan? {
        do {
            let root = destinationDirectory ?? directory
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let localSourceData = try encoder.encode(localSources)
            guard let sourcesGz = payload.sourcesGz,
                  let sourceData = Self.gunzip(sourcesGz, maxOutputBytes: Self.maxSourcesRawBytes),
                  let merged = mergeSourcesJSON(
                      localData: localSourceData,
                      incomingData: sourceData,
                      pinnedLocalSourceIDs: Self.deviceSettings(in: root).optedOutSourceIDs
                  ) else { return nil }
            var files: [URL: Data] = [root.appendingPathComponent("sources.json"): merged.data]
            if let credentialReference {
                files[root.appendingPathComponent("paired-credential-reference.json")] = credentialReference
            }
            guard let radio = Self.radioStationsInstall(
                payload,
                into: &files,
                root: root,
                hasExistingRadioStations: hasExistingRadioStations
            ) else { return nil }
            return TVPayloadInstallPlan(
                files: files,
                radioStationsToMerge: radio.radioStationsToMerge,
                replacesRadioStations: radio.replacesRadioStations
            )
        } catch {
            plog("TV sources transaction failed: \(error.localizedDescription)")
            return nil
        }
    }

    nonisolated func applyTVPayloadInstall(
        _ files: [URL: Data],
        destinationDirectory: URL? = nil,
        fileWriter: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) -> Bool {
        do {
            let root = destinationDirectory ?? directory
            try SnapshotFileTransaction(directory: root.appendingPathComponent("snapshot-transaction"))
                .apply(files, writer: fileWriter)
            return true
        } catch {
            plog("TV snapshot transaction failed: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func applyLANPayload(_ payload: LANSyncPayload) -> Bool {
        guard payload.isCompleteForTransfer else { return false }
        return installTVPayload(payload, credentialReference: nil)
    }

    // MARK: - Streaming Catalog Import & Portable Artwork Restoration

    /// The same answer as `MusicLibrary.portableArtworkEligibleNames(songs:assetStore:)`, read from the catalog page by
    /// page. Throws rather than returning part of the library; an install never cancels it halfway (the default).
    nonisolated static func portableArtworkEligibleNamesFromCatalog(
        _ catalog: LibraryCatalog,
        assetStore: MetadataAssetStore = .shared,
        isCancelled: () -> Bool = { false }
    ) throws -> PortableCoverEligibility {
        var eligibleNames = PortableCoverEligibility(minimumSongCapacity: try catalog.songCount(.everything))
        try catalog.forEachSong(.everything) { _, song in
            if isCancelled() { throw CancellationError() }
            eligibleNames.admitCovers(of: song)
            return true
        }
        let artistKeys = try catalog.artistKeys(visibleOnly: false).keys
        let batchSize = 500
        var start = 0
        while start < artistKeys.count {
            if isCancelled() { throw CancellationError() }
            let end = min(artistKeys.count, start + batchSize)
            let batch = try catalog.artists(keys: Array(artistKeys[start..<end]), visibleCounts: false)
            for artist in batch { eligibleNames.admitCovers(of: artist) }
            start = end
        }
        return eligibleNames
    }

    struct StreamingCatalogImportOutcome: Sendable {
        let progress: LibraryCatalogImportProgress
        let smallState: MusicLibrary.Snapshot
        let restoredCustomArtworkCount: Int
        let restoredCachedArtworkCount: Int
    }

    nonisolated static func importSnapshotIntoCatalogStreaming(
        snapshotURL: URL,
        destinationDirectory: URL,
        existingCatalog: LibraryCatalog? = nil,
        groupingConfiguration: LibraryGroupingConfiguration = .init(),
        disabledSourceIDs: Set<String> = [],
        excludingSong: (@Sendable (Song) -> Bool)? = nil,
        assetStore: MetadataAssetStore = .shared,
        batchSize: Int = LibraryScale.importBatchSize,
        rewriteSonglessSnapshot: Bool = false
    ) throws -> StreamingCatalogImportOutcome {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let mapped = try Data(contentsOf: snapshotURL, options: .mappedIfSafe)
        let reader = try TopLevelJSONArrayReader(data: mapped, key: "songs")
        let decoder = makeSnapshotDecoder()
        var head = try decoder.decode(MusicLibrary.Snapshot.self, from: reader.objectWithEmptyArray())
        let snapshotImportID = MusicLibrary.snapshotImportID(for: mapped)

        let catalogURL = destinationDirectory.appendingPathComponent("library-catalog.sqlite")
        let catalog = try existingCatalog ?? LibraryCatalog(path: catalogURL.path)

        for sourceID in disabledSourceIDs.sorted() {
            try catalog.setSourceEnabled(false, sourceID: sourceID)
        }
        try catalog.setGroupingConfiguration(groupingConfiguration)

        let artistNames = groupingConfiguration.artistNames
        let progress = try LibraryCatalogImporter.importInlineJSONSongs(
            from: snapshotURL,
            into: catalog,
            batchSize: max(1, batchSize),
            excludingSong: excludingSong,
            repairSong: { song in
                MusicLibrary.repairLegacySongForUpgrade(&song, configuration: artistNames)
            }
        )
        if try catalog.groupingNeedsRebuild {
            try catalog.rebuildGrouping()
        }
        _ = try? catalog.buildPendingSortIndexes()
        // 刚建好的本地化索引先验证再信任(不一致的拆掉并隔离);验证不了留给后台空闲维护。
        _ = try? catalog.verifyLocalizedIndexesIfNeeded()
        try catalog.markAuthoritative(
            migratedInSession: CatalogUpgradeLaunchSession.currentID,
            minimumSongsContentRevision: progress.imported > 0 ? 1 : 0
        )
        try? catalog.setMirrorMetadata([catalogLastSnapshotImportIDKey: snapshotImportID])

        let hasCachedArtwork = head.artworkCacheReferences != nil && head.cachedArtworkAssets != nil
        let eligibleNames: PortableCoverEligibility = hasCachedArtwork
            ? try portableArtworkEligibleNamesFromCatalog(catalog, assetStore: assetStore)
            : []
        let restored = MusicLibrary.restorePortableArtwork(
            customAssets: head.artworkAssets ?? [:],
            cachedAssets: head.cachedArtworkAssets ?? [:],
            references: head.artworkCacheReferences ?? [:],
            eligibleNames: eligibleNames,
            assetStore: assetStore
        )

        head.songs = []
        head.artworkAssets = nil
        head.cachedArtworkAssets = nil
        head.artworkCacheReferences = nil
        head.coverContentSongIDs = nil
        if rewriteSonglessSnapshot {
            head.separateSongStore = true
            let songless = try makeSnapshotEncoder().encode(head)
            try songless.write(to: snapshotURL, options: .atomic)
        }

        return StreamingCatalogImportOutcome(
            progress: progress,
            smallState: head,
            restoredCustomArtworkCount: restored.custom,
            restoredCachedArtworkCount: restored.cached
        )
    }
}
