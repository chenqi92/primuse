import CloudKit
import Foundation
import PrimuseKit

extension LibrarySnapshotSync {
    static let snapshotReceivePageSize = 1_000
    static let catalogLastSnapshotImportIDKey = "snapshot.lastImportID"

    // MARK: - Streaming JSON Snapshot Validation & Splicing

    nonisolated static func makeSnapshotDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    nonisolated static func makeSnapshotEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    /// Inflates zlib-compressed snapshot bytes into a file-backed mapped `Data` via `LibraryCatalogExportOutput`
    /// so multi-tens-of-MB payloads stay in clean mapped pages rather than dirty heap allocations.
    nonisolated static func gunzipToMappedData(
        _ gz: Data,
        maxOutputBytes: Int = maxLibraryRawBytes
    ) -> Data? {
        let output = LibraryCatalogExportOutput(head: Data())
        do {
            _ = try inflateZlib(gz, maxOutputBytes: maxOutputBytes) { chunk in
                if let base = chunk.baseAddress, chunk.count > 0 {
                    output.append(Data(bytes: base, count: chunk.count))
                }
            }
            return try output.finish()
        } catch {
            plog("LibrarySnapshotSync: streaming mapped decompress failed — \(error)")
            return nil
        }
    }

    /// Validates an incoming snapshot JSON buffer page-by-page without ever materializing a whole-library `[Song]`.
    nonisolated static func isValidSnapshotDataStreaming(
        _ data: Data,
        pageSize: Int = snapshotReceivePageSize
    ) -> Bool {
        let decoder = makeSnapshotDecoder()
        guard let reader = try? TopLevelJSONArrayReader(data: data, key: "songs"),
              (try? decoder.decode(MusicLibrary.Snapshot.self, from: reader.objectWithEmptyArray())) != nil else {
            return false
        }
        var pages = reader.pages(maximumCount: max(1, pageSize))
        while true {
            let valid: Bool? = autoreleasepool {
                do {
                    guard let pageData = try pages.next() else { return nil }
                    _ = try decoder.decode([Song].self, from: pageData)
                    return true
                } catch {
                    return false
                }
            }
            guard let valid else { return true }
            if !valid { return false }
        }
    }

    nonisolated static func isValidSnapshotFileStreaming(
        at url: URL,
        pageSize: Int = snapshotReceivePageSize
    ) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        return isValidSnapshotDataStreaming(data, pageSize: pageSize)
    }

    /// Reads the small non-song state of `library-cache.json` (plus any `SnapshotDelta`) without decoding `"songs"`.
    nonisolated static func persistedSmallStateSnapshotData(at url: URL) throws -> Data {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let reader = try TopLevelJSONArrayReader(data: data, key: "songs")
        let decoder = makeSnapshotDecoder()
        let snapshot = try decoder.decode(MusicLibrary.Snapshot.self, from: reader.objectWithEmptyArray())
        let merged = try MusicLibrary.applyingSnapshotDelta(
            to: snapshot,
            at: url,
            fingerprint: MusicLibrary.snapshotFingerprint(at: url)
        )
        return try makeSnapshotEncoder().encode(merged)
    }

    /// Splices an encoded songless `MusicLibrary.Snapshot` head with pre-encoded inner `"songs"` element bytes
    /// (`songBytes` excludes the outer `[` and `]`). Returns `nil` when total bytes exceed `byteLimit`.
    nonisolated static func spliceSnapshotHeadWithSongBytes(
        head: MusicLibrary.Snapshot,
        songBytes: Data,
        byteLimit: Int = .max,
        encoder: JSONEncoder = makeSnapshotEncoder()
    ) throws -> Data? {
        let envelope = try snapshotEnvelope(head: head, encoder: encoder)
        guard envelope.prefix.count + envelope.suffix.count <= byteLimit - songBytes.count else { return nil }
        let output = LibraryCatalogExportOutput(head: envelope.prefix)
        if !songBytes.isEmpty {
            output.append(songBytes)
        }
        output.append(envelope.suffix)
        return try output.finish()
    }

    /// 不带歌的快照编好后从 `"songs":[` 处分成前后两半,中间接各首歌的 JSON。
    nonisolated static func snapshotEnvelope(
        head: MusicLibrary.Snapshot,
        encoder: JSONEncoder
    ) throws -> (prefix: Data, suffix: Data) {
        var cleanHead = head
        cleanHead.songs = []
        let encodedHead = try encoder.encode(cleanHead)
        let headReader = try TopLevelJSONArrayReader(data: encodedHead, key: "songs")
        return (
            Data(encodedHead[..<(headReader.arrayRange.lowerBound + 1)]),
            Data(encodedHead[(headReader.arrayRange.upperBound - 1)...])
        )
    }

    nonisolated static func appendEncodedSongPage(
        _ page: [Song],
        to output: LibraryCatalogExportOutput,
        hasWrittenAny: inout Bool,
        encoder: JSONEncoder
    ) throws {
        guard !page.isEmpty else { return }
        let encoded = try encoder.encode(page)
        guard encoded.count >= 2 else { return }
        if hasWrittenAny {
            output.append(UInt8(ascii: ","))
        }
        output.append(Data(encoded.dropFirst().dropLast()))
        hasWrittenAny = true
    }

    // MARK: - Streaming User-State & Multi-Device Snapshot Reconciliation

    nonisolated static func mergingSnapshotHeadUserState(
        local: MusicLibrary.Snapshot,
        into incoming: inout MusicLibrary.Snapshot,
        locallyRetainedSongIDs: Set<String>
    ) {
        var membership = incoming.playlistSongIDs ?? [:]
        var pending = incoming.pendingPlaylistIdentities ?? [:]
        for playlist in local.playlists {
            if let index = incoming.playlists.firstIndex(where: { $0.id == playlist.id }) {
                if PlaylistReconciliationPolicy.winner(local: playlist, remote: incoming.playlists[index]) == .local {
                    incoming.playlists[index] = playlist
                    membership[playlist.id] = local.playlistSongIDs?[playlist.id] ?? []
                    pending[playlist.id] = local.pendingPlaylistIdentities?[playlist.id] ?? []
                } else if !incoming.playlists[index].isDeleted {
                    let retained = (local.playlistSongIDs?[playlist.id] ?? []).filter {
                        locallyRetainedSongIDs.contains($0)
                    }
                    var seen = Set(membership[playlist.id] ?? [])
                    membership[playlist.id, default: []].append(
                        contentsOf: retained.filter { seen.insert($0).inserted }
                    )
                }
            } else {
                incoming.playlists.append(playlist)
                membership[playlist.id] = local.playlistSongIDs?[playlist.id] ?? []
                pending[playlist.id] = local.pendingPlaylistIdentities?[playlist.id] ?? []
            }
        }
        incoming.playlistSongIDs = membership
        incoming.pendingPlaylistIdentities = pending

        var pendingEntries = incoming.playlistPendingEntries ?? [:]
        for (id, entry) in local.playlistPendingEntries ?? [:] where pendingEntries[id] == nil {
            pendingEntries[id] = entry
        }
        incoming.playlistPendingEntries = pendingEntries.isEmpty ? nil : pendingEntries

        var smart = incoming.smartPlaylists ?? []
        for playlist in local.smartPlaylists ?? [] {
            if let index = smart.firstIndex(where: { $0.id == playlist.id }) {
                if playlist.updatedAt > smart[index].updatedAt { smart[index] = playlist }
            } else {
                smart.append(playlist)
            }
        }
        incoming.smartPlaylists = smart

        var recent = Set<String>()
        incoming.recentPlaybackSongIDs = Array(
            ((local.recentPlaybackSongIDs ?? []) + (incoming.recentPlaybackSongIDs ?? []))
                .filter { recent.insert($0).inserted }.prefix(100)
        )

        var identities = Set<MusicLibrary.PendingSongIdentity>()
        incoming.pendingHistoryIdentities = ((local.pendingHistoryIdentities ?? []) + (incoming.pendingHistoryIdentities ?? []))
            .filter { identities.insert($0).inserted }

        let mergedTombstones = LibrarySongTombstoneLedgerMergePolicy.merge(
            localIdentities: local.deletedSongIdentities,
            localDetails: local.deletedSongIdentityDetails,
            incomingIdentities: incoming.deletedSongIdentities,
            incomingDetails: incoming.deletedSongIdentityDetails
        )
        incoming.deletedSongIdentities = mergedTombstones.identities
        incoming.deletedSongIdentityDetails = mergedTombstones.details.isEmpty
            ? nil
            : mergedTombstones.details

        var reviewsBySubject = Dictionary(
            (incoming.libraryReviews ?? []).map { ($0.subject.storageKey, $0) },
            uniquingKeysWith: { lhs, rhs in
                LibraryReviewReconciliationPolicy.winner(local: lhs, remote: rhs)
            }
        )
        for localReview in local.libraryReviews ?? [] {
            if let incomingReview = reviewsBySubject[localReview.subject.storageKey] {
                reviewsBySubject[localReview.subject.storageKey] =
                    LibraryReviewReconciliationPolicy.winner(local: localReview, remote: incomingReview)
            } else {
                reviewsBySubject[localReview.subject.storageKey] = localReview
            }
        }
        incoming.libraryReviews = reviewsBySubject.values.sorted { $0.id < $1.id }

        let insights = LibraryInsightEditing.merged(
            local.libraryInsights ?? [],
            incoming.libraryInsights ?? []
        )
        incoming.libraryInsights = insights.isEmpty ? nil : insights

        let chapters = SpokenChapterRecord.merge(
            local.generatedChapters ?? [],
            incoming.generatedChapters ?? []
        )
        incoming.generatedChapters = chapters.isEmpty ? nil : chapters
    }

    nonisolated static func mergingSnapshotUserStateStreaming(
        localData: Data,
        incomingData: Data,
        locallyRetainedSongIDs: Set<String>
    ) throws -> Data {
        let decoder = makeSnapshotDecoder()
        let encoder = makeSnapshotEncoder()
        let localReader = try TopLevelJSONArrayReader(data: localData, key: "songs")
        let incomingReader = try TopLevelJSONArrayReader(data: incomingData, key: "songs")
        let localHead = try decoder.decode(MusicLibrary.Snapshot.self, from: localReader.objectWithEmptyArray())
        var incomingHead = try decoder.decode(MusicLibrary.Snapshot.self, from: incomingReader.objectWithEmptyArray())
        mergingSnapshotHeadUserState(
            local: localHead,
            into: &incomingHead,
            locallyRetainedSongIDs: locallyRetainedSongIDs
        )
        let innerStart = incomingReader.arrayRange.lowerBound + 1
        let innerEnd = incomingReader.arrayRange.upperBound - 1
        let rawSongs = innerStart < innerEnd ? Data(incomingData[innerStart..<innerEnd]) : Data()
        guard let spliced = try spliceSnapshotHeadWithSongBytes(
            head: incomingHead,
            songBytes: rawSongs,
            encoder: encoder
        ) else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        return spliced
    }

    /// Merges per-device snapshots (`payloads` ordered newest-first) page-by-page without allocating a
    /// whole-library `[Song]` array in memory.
    nonisolated static func mergingDeviceSnapshotsStreaming(
        _ payloads: [Data],
        byteLimit: Int = .max,
        wholeCatalogSourceIDs: Set<String> = [],
        pageSize: Int = snapshotReceivePageSize
    ) throws -> (data: Data, skippedDeviceCount: Int) {
        guard let newestData = payloads.first else { throw CocoaError(.fileReadCorruptFile) }
        guard payloads.count > 1 else { return (newestData, 0) }

        let effectivePageSize = max(1, pageSize)
        let decoder = makeSnapshotDecoder()
        let encoder = makeSnapshotEncoder()

        let firstReader = try TopLevelJSONArrayReader(data: newestData, key: "songs")
        var mergedHead = try decoder.decode(MusicLibrary.Snapshot.self, from: firstReader.objectWithEmptyArray())

        var knownSongIDs = Set<String>()
        var newerCounts: [String: Int] = [:]
        var firstPages = firstReader.pages(maximumCount: effectivePageSize)
        while true {
            let hasMore: Bool = try autoreleasepool {
                guard let pageData = try firstPages.next() else { return false }
                for song in try decoder.decode([Song].self, from: pageData) {
                    knownSongIDs.insert(song.id)
                    newerCounts[song.sourceID, default: 0] += 1
                }
                return true
            }
            if !hasMore { break }
        }
        // 收下的歌一台设备一段,全部收完才写成一份。以前每多一台设备就把前面的整份再抄两遍,合四台要写六七倍。
        var songSegments: [Data] = []
        var songByteCount = 0
        if !knownSongIDs.isEmpty {
            let range = firstReader.arrayRange
            songSegments.append(newestData[(range.lowerBound + 1)..<(range.upperBound - 1)])
            songByteCount = range.count - 2
        }
        var envelope: (prefix: Data, suffix: Data)?
        var skippedDeviceCount = 0

        for olderData in payloads.dropFirst() {
            let olderReader = try TopLevelJSONArrayReader(data: olderData, key: "songs")
            let olderHead = try decoder.decode(MusicLibrary.Snapshot.self, from: olderReader.objectWithEmptyArray())

            var admitted: [String: Bool] = [:]
            if !wholeCatalogSourceIDs.isEmpty {
                var olderCounts: [String: Int] = [:]
                var countPages = olderReader.pages(maximumCount: effectivePageSize)
                while true {
                    let hasMore: Bool = try autoreleasepool {
                        guard let pageData = try countPages.next() else { return false }
                        let page = try decoder.decode([Song].self, from: pageData)
                        for song in page {
                            olderCounts[song.sourceID, default: 0] += 1
                        }
                        return true
                    }
                    if !hasMore { break }
                }
                for sourceID in olderCounts.keys {
                    admitted[sourceID] = LibrarySnapshotDeviceManifestPolicy.admitsOlderDeviceSongs(
                        sourceID: sourceID,
                        newerDeviceSongCounts: newerCounts,
                        olderDeviceSongCounts: olderCounts,
                        wholeCatalogSourceIDs: wholeCatalogSourceIDs
                    )
                }
            }

            var candidateIDs = knownSongIDs
            var candidateCounts = newerCounts
            let addedSongsOutput = LibraryCatalogExportOutput(head: Data())
            var hasWrittenAdded = false
            var isOverLimit = false
            var olderPages = olderReader.pages(maximumCount: effectivePageSize)
            while !isOverLimit {
                let hasMore: Bool = try autoreleasepool {
                    guard let pageData = try olderPages.next() else { return false }
                    let page = try decoder.decode([Song].self, from: pageData)
                    let kept = page.filter {
                        admitted[$0.sourceID, default: true] && candidateIDs.insert($0.id).inserted
                    }
                    for song in kept { candidateCounts[song.sourceID, default: 0] += 1 }
                    try appendEncodedSongPage(kept, to: addedSongsOutput, hasWrittenAny: &hasWrittenAdded, encoder: encoder)
                    return true
                }
                if !hasMore { break }
                // 光是歌就放不下了,这台设备反正要跳过,不必写完。
                isOverLimit = addedSongsOutput.count > byteLimit - songByteCount
            }
            guard !isOverLimit else {
                skippedDeviceCount += 1
                continue
            }
            let addedSongBytes = hasWrittenAdded ? try addedSongsOutput.finish() : Data()
            let separator = addedSongBytes.isEmpty || songSegments.isEmpty ? 0 : 1
            let candidateByteCount = songByteCount + separator + addedSongBytes.count

            var candidateHead = mergedHead
            absorbPortableArtwork(from: olderHead, into: &candidateHead)
            mergingSnapshotHeadUserState(
                local: olderHead,
                into: &candidateHead,
                locallyRetainedSongIDs: []
            )
            let candidateEnvelope = try snapshotEnvelope(head: candidateHead, encoder: encoder)
            guard candidateEnvelope.prefix.count + candidateEnvelope.suffix.count <= byteLimit - candidateByteCount else {
                skippedDeviceCount += 1
                continue
            }
            envelope = candidateEnvelope
            mergedHead = candidateHead
            if !addedSongBytes.isEmpty { songSegments.append(addedSongBytes) }
            songByteCount = candidateByteCount
            knownSongIDs = candidateIDs
            newerCounts = candidateCounts
        }

        guard let envelope else { return (newestData, skippedDeviceCount) }
        let output = LibraryCatalogExportOutput(head: envelope.prefix)
        for (index, segment) in songSegments.enumerated() {
            if index > 0 { output.append(UInt8(ascii: ",")) }
            output.append(segment)
        }
        output.append(envelope.suffix)
        return (try output.finish(), skippedDeviceCount)
    }

    private nonisolated static func absorbPortableArtwork(
        from older: MusicLibrary.Snapshot,
        into merged: inout MusicLibrary.Snapshot
    ) {
        var artworkBytes = (merged.artworkAssets ?? [:]).values.reduce(0) { $0 + $1.count }
            + (merged.cachedArtworkAssets ?? [:]).values.reduce(0) { $0 + $1.count }
        func absorb(_ incoming: [String: Data]?, into target: inout [String: Data]?) {
            guard let incoming, !incoming.isEmpty else { return }
            var current = target ?? [:]
            for (key, data) in incoming where current[key] == nil {
                guard artworkBytes + data.count <= MusicLibrary.portableArtworkBudgetBytes else { continue }
                current[key] = data
                artworkBytes += data.count
            }
            target = current
        }
        absorb(older.artworkAssets, into: &merged.artworkAssets)
        absorb(older.cachedArtworkAssets, into: &merged.cachedArtworkAssets)
        if let references = older.artworkCacheReferences, !references.isEmpty {
            merged.artworkCacheReferences = (merged.artworkCacheReferences ?? [:])
                .merging(references) { current, _ in current }
        }
        if let catalogs = older.automaticArtistArtworkCatalogs, !catalogs.isEmpty {
            var known = Set((merged.automaticArtistArtworkCatalogs ?? []).map(\.sourceID))
            merged.automaticArtistArtworkCatalogs = (merged.automaticArtistArtworkCatalogs ?? [])
                + catalogs.filter { known.insert($0.sourceID).inserted }
        }
        if let overrides = older.artworkOverrides, !overrides.isEmpty {
            var known = Set((merged.artworkOverrides ?? []).map(\.owner.storageKey))
            merged.artworkOverrides = (merged.artworkOverrides ?? [])
                + overrides.filter { known.insert($0.owner.storageKey).inserted }
        }
    }

    // MARK: - CloudKit Record Extraction & Multi-Device Download

    static func libraryData(from record: CKRecord) throws -> Data? {
        if let gz = record["libraryGz"] as? Data {
            guard let raw = gunzipToMappedData(Data(gz), maxOutputBytes: maxLibraryRawBytes),
                  raw.count <= maxLibraryRawBytes else { return nil }
            return raw
        }
        if let url = (record["library"] as? CKAsset)?.fileURL {
            guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= maxLibraryRawBytes else { return nil }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }
        return nil
    }

    @discardableResult
    func download() async -> Bool {
        guard let database else {
            plog("LibrarySnapshotSync: CloudKit unavailable in this build, skip download")
            return false
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let record = try await database.record(for: recordID)
            let gzSize = (record["libraryGz"] as? Data)?.count
            let hasAsset = record["library"] as? CKAsset != nil
            plog("LibrarySnapshotSync: record fields libraryGz=\(gzSize.map { "\($0)B" } ?? "nil") library(asset)=\(hasAsset) keys=\(record.allKeys())")
            var changed = false
            if extractSnapshot(record, gzKey: "libraryGz", assetKey: "library", to: libraryCacheURL, fm: fm) {
                changed = true
            }
            _ = extractSourcesSnapshot(record, to: sourcesURL, fm: fm)
            _ = extractRadioStationsSnapshot(record, to: radioStationsURL, fm: fm)
            Self.restoreLyrics(from: record, fm: fm)
            plog("LibrarySnapshotSync: downloaded snapshot (library=\(changed))")
            return changed
        } catch {
            plog("LibrarySnapshotSync: no snapshot / download failed — \(error)")
            return false
        }
    }

    func extractSnapshot(
        _ record: CKRecord,
        gzKey: String,
        assetKey: String,
        to dest: URL,
        fm: FileManager
    ) -> Bool {
        if let gzField = record[gzKey] as? Data {
            let gz = Data(gzField)
            guard let bytes = Self.gunzipToFile(
                gz,
                maxOutputBytes: Self.maxLibraryRawBytes,
                destination: dest,
                fm: fm,
                validate: { Self.isValidSnapshotFileStreaming(at: $0) }
            ) else {
                plog("LibrarySnapshotSync: extract \(gzKey) DECOMPRESS failed (\(gz.count)B)")
                return false
            }
            plog("LibrarySnapshotSync: extract \(gzKey) OK → \(bytes)B at \(dest.path)")
            return true
        }
        if let asset = record[assetKey] as? CKAsset,
           let url = asset.fileURL,
           fm.fileExists(atPath: url.path),
           let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size <= Self.maxLibraryRawBytes,
           let data = try? Data(contentsOf: url, options: .mappedIfSafe),
           Self.isValidSnapshotDataStreaming(data) {
            do {
                try fm.createDirectory(
                    at: dest.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: dest, options: .atomic)
                return true
            } catch {
                plog("LibrarySnapshotSync: write validated asset failed — \(error)")
                return false
            }
        }
        return false
    }

    func extractRadioStationsSnapshot(_ record: CKRecord, to dest: URL, fm: FileManager) -> Bool {
        let data: Data?
        if let gzField = record["radioStationsGz"] as? Data {
            data = Self.gunzip(Data(gzField), maxOutputBytes: Self.maxRadioStationsRawBytes)
        } else if let asset = record["radioStations"] as? CKAsset,
                  let url = asset.fileURL,
                  fm.fileExists(atPath: url.path),
                  let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= Self.maxRadioStationsRawBytes {
            data = try? Data(contentsOf: url)
        } else {
            data = nil
        }
        guard let data, Self.radioStations(from: data) != nil else { return false }
        do {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest, options: .atomic)
            plog("LibrarySnapshotSync: restored radio stations (\(data.count)B)")
            return true
        } catch {
            plog("LibrarySnapshotSync: radio stations write failed — \(error)")
            return false
        }
    }

    static func restoreLyrics(from record: CKRecord, fm: FileManager) {
        guard let gzField = record["lyricsGz"] as? Data,
              let raw = gunzip(gzField, maxOutputBytes: maxLyricsBlobRawBytes) else { return }
        writeLyrics(blob: raw, fm: fm)
    }

    enum TVPayloadDownloadOutcome: Sendable {
        case payload(LANSyncPayload)
        case skipped(TVCloudSnapshotInstallPolicy.Disposition)
        case unavailable(TVCloudSnapshotFetchFailure)
    }

    /// Downloads and merges all device snapshots from CloudKit page-by-page for Apple TV.
    func downloadTVPayload() async -> LANSyncPayload? {
        guard case .payload(let payload) = await downloadTVPayloadIfNeeded(
            installedChangeTag: nil,
            lastLANInstallAt: nil
        ) else {
            return nil
        }
        return payload
    }

    enum DeviceRecordBatchOutcome<Record> {
        case resolved([(entry: LibrarySnapshotDeviceEntry, record: Record)])
        case unavailable(TVCloudSnapshotFetchFailure)
    }

    /// Resolves a batch of per-device CloudKit records. Only `CKError.unknownItem`
    /// is treated as genuinely absent; every other per-record error (network failure,
    /// service unavailable, rate limit, zone busy, etc.) aborts the batch so Apple TV
    /// never installs a partial snapshot that wipes another device's catalog.
    nonisolated static func resolveDeviceRecordBatch<Record>(
        ordered: [LibrarySnapshotDeviceEntry],
        ids: [CKRecord.ID],
        results: [CKRecord.ID: Result<Record, Error>]
    ) -> DeviceRecordBatchOutcome<Record> {
        var resolved: [(entry: LibrarySnapshotDeviceEntry, record: Record)] = []
        for (entry, id) in zip(ordered, ids) {
            switch results[id] {
            case .success(let record)?:
                resolved.append((entry, record))
            case .failure(let error)?:
                if let ckError = error as? CKError, ckError.code == .unknownItem {
                    plog("LibrarySnapshotSync: device library record genuinely absent (.unknownItem) device=\(entry.deviceID.prefix(8))…")
                    continue
                }
                let failure = Self.tvSnapshotFetchFailure(for: error)
                plog("LibrarySnapshotSync: device library record fetch failed (\(failure)) device=\(entry.deviceID.prefix(8))… — \(error.localizedDescription)")
                return .unavailable(failure)
            case nil:
                plog("LibrarySnapshotSync: device library record omitted from CloudKit batch device=\(entry.deviceID.prefix(8))…")
                return .unavailable(.transient(retryAfter: nil))
            }
        }
        return .resolved(resolved)
    }

    typealias DownloadedDeviceLibrary = (entry: LibrarySnapshotDeviceEntry?, library: Data, lyricsGz: Data?)

    /// 各台设备的曲库。记录取到了、里面的曲库却解不开或超限,再等也不会好,要那台设备重新上传:只跳过这一台,
    /// 为它停下整次同步,别的设备的改动就再也到不了电视。标签每台都记,跳过的也算 —— 对不上的话,云端没变也会每次整份重下。
    static func readableDeviceLibraries(
        in records: [(entry: LibrarySnapshotDeviceEntry, record: CKRecord)]
    ) throws -> (libraries: [DownloadedDeviceLibrary], changeTags: [String: String?]) {
        var libraries: [DownloadedDeviceLibrary] = []
        var changeTags: [String: String?] = [:]
        for (entry, record) in records {
            changeTags[entry.deviceID] = record.recordChangeTag
            guard let raw = try libraryData(from: record) else {
                plog("TV snapshot download: device library unreadable or over limit device=\(entry.deviceID.prefix(8))…")
                continue
            }
            libraries.append((entry, raw, record["lyricsGz"] as? Data))
        }
        return (libraries, changeTags)
    }

    /// Checks lightweight CloudKit record headers first when a baseline tag/timestamp exists,
    /// avoiding 60MB+ multi-device snapshot downloads and merges on launches where nothing changed.
    func downloadTVPayloadIfNeeded(
        installedChangeTag: String?,
        lastLANInstallAt: Date?
    ) async -> TVPayloadDownloadOutcome {
        guard let database else {
            plog("TV snapshot download skipped: no CloudKit database")
            return .unavailable(.disabled)
        }
        do {
            for _ in 0..<3 {
                if installedChangeTag != nil || lastLANInstallAt != nil {
                    let headerMap = try await database.records(
                        for: [recordID],
                        desiredKeys: [LibrarySnapshotDeviceManifestPolicy.manifestFieldKey, "modifiedAt"]
                    )
                    if case .success(let headerRecord)? = headerMap[recordID] {
                        let manifest = LibrarySnapshotDeviceManifestPolicy.decode(
                            headerRecord[LibrarySnapshotDeviceManifestPolicy.manifestFieldKey] as? Data
                        )
                        var deviceTags: [String: String?] = [:]
                        var deviceDates: [Date] = []
                        if !manifest.isEmpty {
                            let ordered = LibrarySnapshotDeviceManifestPolicy.mergeOrder(manifest)
                            let ids = ordered.map {
                                CKRecord.ID(recordName: LibrarySnapshotDeviceManifestPolicy.recordName(forDevice: $0.deviceID))
                            }
                            let deviceHeaders = try await database.records(for: ids, desiredKeys: [])
                            switch Self.resolveDeviceRecordBatch(ordered: ordered, ids: ids, results: deviceHeaders) {
                            case .resolved(let resolvedHeaders):
                                for (entry, devHeader) in resolvedHeaders {
                                    deviceTags[entry.deviceID] = devHeader.recordChangeTag
                                    deviceDates.append(entry.modifiedAt)
                                }
                            case .unavailable(let failure):
                                return .unavailable(failure)
                            }
                        }
                        let candidateTag = LibrarySnapshotDeviceManifestPolicy.compositeChangeTag(
                            manifestRecordTag: headerRecord.recordChangeTag,
                            deviceRecordTags: deviceTags
                        )
                        let headerModifiedAt = headerRecord["modifiedAt"] as? Date ?? headerRecord.modificationDate
                        let candidateModifiedAt = (deviceDates + [headerModifiedAt].compactMap { $0 }).max()
                        let disposition = TVCloudSnapshotInstallPolicy.disposition(
                            cloudChangeTag: candidateTag,
                            installedChangeTag: installedChangeTag,
                            cloudModifiedAt: candidateModifiedAt,
                            lastLANInstallAt: lastLANInstallAt
                        )
                        if disposition != .install {
                            plog("TV snapshot download skipped (\(disposition)): cloud snapshot unchanged")
                            return .skipped(disposition)
                        }
                    }
                }

                let record = try await database.record(for: recordID)
                let manifest = LibrarySnapshotDeviceManifestPolicy.decode(
                    record[LibrarySnapshotDeviceManifestPolicy.manifestFieldKey] as? Data
                )
                var libraries: [DownloadedDeviceLibrary] = []
                var deviceTags: [String: String?] = [:]
                if manifest.isEmpty {
                    guard let raw = try Self.libraryData(from: record) else {
                        plog("TV snapshot download: singleton record has no readable library")
                        return .unavailable(.unusable)
                    }
                    libraries.append((nil, raw, record["lyricsGz"] as? Data))
                } else {
                    let ordered = LibrarySnapshotDeviceManifestPolicy.mergeOrder(manifest)
                    let ids = ordered.map {
                        CKRecord.ID(recordName: LibrarySnapshotDeviceManifestPolicy.recordName(forDevice: $0.deviceID))
                    }
                    let results = try await database.records(for: ids)
                    let resolvedDevices: [(entry: LibrarySnapshotDeviceEntry, record: CKRecord)]
                    switch Self.resolveDeviceRecordBatch(ordered: ordered, ids: ids, results: results) {
                    case .resolved(let records):
                        resolvedDevices = records
                    case .unavailable(let failure):
                        return .unavailable(failure)
                    }
                    (libraries, deviceTags) = try Self.readableDeviceLibraries(in: resolvedDevices)
                    guard !libraries.isEmpty else {
                        plog("TV snapshot download: no readable device library (manifest=\(manifest.count))")
                        return .unavailable(.unusable)
                    }
                }
                var rawLibrary = libraries[0].library
                if libraries.count > 1 {
                    let merged = try Self.mergingDeviceSnapshotsStreaming(
                        libraries.map(\.library),
                        byteLimit: Self.maxLibraryRawBytes,
                        wholeCatalogSourceIDs: Self.wholeCatalogSourceIDs(
                            in: sourcesSnapshotData(from: record, fm: .default)
                        )
                    )
                    rawLibrary = merged.data
                    if merged.skippedDeviceCount > 0 {
                        plog("TV snapshot download: merged library over limit, skippedDevices=\(merged.skippedDeviceCount) limit=\(Self.maxLibraryRawBytes) bytes=\(rawLibrary.count) devices=\(libraries.count)")
                    }
                }
                guard rawLibrary.count <= Self.maxLibraryRawBytes else {
                    plog("TV snapshot download: merged library too large bytes=\(rawLibrary.count) limit=\(Self.maxLibraryRawBytes) devices=\(libraries.count)")
                    return .unavailable(.unusable)
                }
                guard Self.isValidSnapshotDataStreaming(rawLibrary) else {
                    plog("TV snapshot download: merged library does not decode bytes=\(rawLibrary.count)")
                    return .unavailable(.unusable)
                }
                guard let sourceData = sourcesSnapshotData(from: record, fm: .default) else {
                    plog("TV snapshot download: sources missing from snapshot record")
                    return .unavailable(.unusable)
                }
                guard let sourcesGz = Self.gzip(sourceData) else {
                    plog("TV snapshot download: sources gzip failed")
                    return .unavailable(.unusable)
                }
                let credentialSnapshot = await downloadCredentialSnapshot(notOlderThan: lastLANInstallAt)
                let latest = try await database.record(for: recordID)
                guard latest.recordChangeTag == record.recordChangeTag else { continue }
                // `rawLibrary` 已经是文件映射承载的解压字节,直接交给流式安装,不再在内存里压缩成 libraryGz 又立刻解压。
                var payload = LANSyncPayload(libraryGz: nil, sourcesGz: sourcesGz,
                                             credentials: credentialSnapshot?.bundle,
                                             rawLibraryData: rawLibrary)
                payload.cloudCredentialsChangeTag = credentialSnapshot?.changeTag
                payload.cloudCredentialsModifiedAt = credentialSnapshot?.modifiedAt
                if let gz = record["radioStationsGz"] as? Data {
                    payload.radioStationsGz = gz
                } else if let url = (record["radioStations"] as? CKAsset)?.fileURL {
                    guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                          size <= Self.maxRadioStationsRawBytes else {
                        plog("TV snapshot download: radio stations asset missing or over limit")
                        return .unavailable(.unusable)
                    }
                    payload.radioStationsGz = Self.gzip(try Data(contentsOf: url))
                }
                payload.lyricsGz = Self.mergedLyricsGz(libraries.map(\.lyricsGz))
                payload.cloudChangeTag = LibrarySnapshotDeviceManifestPolicy.compositeChangeTag(
                    manifestRecordTag: record.recordChangeTag,
                    deviceRecordTags: deviceTags
                )
                let recordModifiedAt = record["modifiedAt"] as? Date ?? record.modificationDate
                payload.cloudModifiedAt = (libraries.compactMap { $0.entry?.modifiedAt } + [recordModifiedAt].compactMap { $0 }).max()
                if libraries.count > 1 {
                    plog("LibrarySnapshotSync: merged \(libraries.count) device libraries for Apple TV")
                }
                return .payload(payload)
            }
        } catch {
            let failure = Self.tvSnapshotFetchFailure(for: error)
            plog("TV snapshot download failed (\(failure)): \(error.localizedDescription)")
            return .unavailable(failure)
        }
        // 三轮都碰上别的设备正在改这份快照:过一会儿再试。
        return .unavailable(.transient(retryAfter: nil))
    }

    /// 把 CloudKit 的错误归成重试要用的几类(见 `TVCloudSnapshotRetryPolicy`)。
    nonisolated static func tvSnapshotFetchFailure(for error: Error) -> TVCloudSnapshotFetchFailure {
        if error is URLError || error is CancellationError { return .transient(retryAfter: nil) }
        guard let ckError = error as? CKError else { return .unusable }
        switch ckError.code {
        case .unknownItem:
            return .snapshotMissing
        case .notAuthenticated, .permissionFailure, .managedAccountRestricted:
            return .accountUnavailable
        default:
            // 网络、限流、服务暂不可用以及其余说不准的错误:退避重试,次数有上限。
            return .transient(retryAfter: ckError.retryAfterSeconds)
        }
    }

    private static func mergedLyricsGz(_ blobs: [Data?]) -> Data? {
        let decoded: [[String: String]] = blobs.compactMap { gz in
            guard let gz, let raw = gunzip(gz, maxOutputBytes: maxLyricsBlobRawBytes) else { return nil }
            return try? JSONDecoder().decode([String: String].self, from: raw)
        }
        guard !decoded.isEmpty else { return nil }
        if decoded.count == 1, let only = blobs.compactMap({ $0 }).first { return only }
        let merged = LibrarySnapshotDeviceManifestPolicy.mergingLyricsBlobs(decoded)
        guard let raw = try? JSONEncoder().encode(merged) else { return nil }
        return gzip(raw)
    }
}
