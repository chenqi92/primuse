#if os(tvOS)
import Foundation
import PrimuseKit

/// On-demand lookup facade for `TVSourceScanner` backed by SQLite `LibraryCatalog`
/// plus an optional small inline array (locally removed file segments or test fixtures).
/// Eliminates materializing whole-source `[Song]` arrays during tvOS scans.
struct TVScanExistingSongCatalog: Sendable {
    let sourceID: String
    let catalog: LibraryCatalog?
    // crash-pattern: allow library-array-property 生产路径仅含本机移除的极少分段条目，或单测小样本
    let inlineSongs: [Song]
    private let inlineByID: [String: Int]
    private let inlineByLocation: [String: Int]

    init(sourceID: String, catalog: LibraryCatalog?, inlineSongs: [Song]) {
        self.sourceID = sourceID
        self.catalog = catalog
        self.inlineSongs = inlineSongs
        var byID: [String: Int] = [:]
        var byLocation: [String: Int] = [:]
        byID.reserveCapacity(inlineSongs.count)
        byLocation.reserveCapacity(inlineSongs.count)
        for (index, song) in inlineSongs.enumerated() {
            let canonical = TVScanPipelinePolicy.canonicalSongID(song.id)
            if byID[canonical] == nil { byID[canonical] = index }
            if byID[song.id] == nil { byID[song.id] = index }
            let loc = Self.locationKey(song)
            if byLocation[loc] == nil { byLocation[loc] = index }
        }
        self.inlineByID = byID
        self.inlineByLocation = byLocation
    }

    nonisolated static func locationKey(_ song: Song) -> String {
        [
            song.sourceID,
            song.filePath,
            song.cueSheetPath ?? "",
            song.isCueTrack ? song.trackNumber.map(String.init) ?? "" : "",
        ].joined(separator: "\u{1F}")
    }

    nonisolated func songCount() -> Int {
        if let catalog, let count = try? catalog.songCount(.source(sourceID)) {
            return count
        }
        return inlineSongs.count
    }

    /// Resolves existing songs matching a small batch of candidate IDs and file paths.
    nonisolated func lookupBatch(
        ids: [String],
        filePaths: [String]
    ) -> (byID: [String: Song], byLocation: [String: Song]) {
        var byID: [String: Song] = [:]
        var byLocation: [String: Song] = [:]
        if let catalog, !ids.isEmpty || !filePaths.isEmpty,
           let rows = try? catalog.existingScanSongs(sourceID: sourceID, ids: ids, filePaths: filePaths) {
            byID.reserveCapacity(rows.count)
            byLocation.reserveCapacity(rows.count)
            for song in rows {
                let canonical = TVScanPipelinePolicy.canonicalSongID(song.id)
                if byID[canonical] == nil { byID[canonical] = song }
                if byID[song.id] == nil { byID[song.id] = song }
                let loc = Self.locationKey(song)
                if byLocation[loc] == nil { byLocation[loc] = song }
            }
        }
        if !inlineSongs.isEmpty {
            for id in ids {
                if byID[id] == nil, let idx = inlineByID[id] {
                    byID[id] = inlineSongs[idx]
                }
            }
            if !filePaths.isEmpty {
                let wantedPaths = Set(filePaths)
                for song in inlineSongs where wantedPaths.contains(song.filePath) {
                    let canonical = TVScanPipelinePolicy.canonicalSongID(song.id)
                    if byID[canonical] == nil { byID[canonical] = song }
                    if byID[song.id] == nil { byID[song.id] = song }
                    let loc = Self.locationKey(song)
                    if byLocation[loc] == nil { byLocation[loc] = song }
                }
            }
        }
        return (byID, byLocation)
    }

    /// Resolves a single candidate when already backed by an in-memory map or inline fallback.
    nonisolated func existingMatch(
        for candidate: Song,
        batchByID: [String: Song],
        batchByLocation: [String: Song]
    ) -> Song? {
        if let hit = batchByID[candidate.id] { return hit }
        let loc = Self.locationKey(candidate)
        if let hit = batchByLocation[loc] { return hit }
        if let idx = inlineByID[candidate.id] ?? inlineByLocation[loc] {
            return inlineSongs[idx]
        }
        return nil
    }

    nonisolated func cueSongs(forFilePaths filePaths: [String]) -> [String: [Song]] {
        var result: [String: [Song]] = [:]
        if let catalog, !filePaths.isEmpty,
           let fromCatalog = try? catalog.scanCueSongs(sourceID: sourceID, filePaths: filePaths) {
            result = fromCatalog
        }
        if !inlineSongs.isEmpty, !filePaths.isEmpty {
            let wanted = Set(filePaths)
            for song in inlineSongs where song.sourceID == sourceID && song.isCueTrack && wanted.contains(song.filePath) {
                var list = result[song.filePath] ?? []
                if !list.contains(where: { $0.id == song.id }) {
                    list.append(song)
                    result[song.filePath] = list
                }
            }
        }
        return result
    }

    nonisolated func systemFolderSongIDs(folderPath: String) -> [String] {
        var ids: [String] = []
        var seen: Set<String> = []
        if let catalog, let found = try? catalog.scanSystemFolderSongIDs(sourceID: sourceID, folderPath: folderPath) {
            for raw in found {
                let id = TVScanPipelinePolicy.canonicalSongID(raw)
                if seen.insert(id).inserted { ids.append(id) }
            }
        }
        if !inlineSongs.isEmpty {
            let grouped = ScanSystemFolderPolicy.songsBySystemFolder(
                inlineSongs,
                folders: TVNFSPathPolicy.systemFolders(enclosing:)
            )
            for song in grouped[folderPath] ?? [] {
                let id = TVScanPipelinePolicy.canonicalSongID(song.id)
                if seen.insert(id).inserted { ids.append(id) }
            }
        }
        return ids
    }

    nonisolated func systemFolderSongs(folderPath: String) -> [Song] {
        if let catalog {
            let ids = systemFolderSongIDs(folderPath: folderPath)
            guard !ids.isEmpty else { return [] }
            return songs(ids: ids)
        }
        let grouped = ScanSystemFolderPolicy.songsBySystemFolder(
            inlineSongs,
            folders: TVNFSPathPolicy.systemFolders(enclosing:)
        )
        return grouped[folderPath] ?? []
    }

    nonisolated func songs(ids: [String]) -> [Song] {
        guard !ids.isEmpty else { return [] }
        var byID: [String: Song] = [:]
        if let catalog {
            for start in stride(from: 0, to: ids.count, by: LibraryScale.importBatchSize) {
                let slice = Array(ids[start..<min(ids.count, start + LibraryScale.importBatchSize)])
                if let fetched = try? catalog.existingScanSongs(sourceID: sourceID, ids: slice, filePaths: []) {
                    for song in fetched {
                        byID[TVScanPipelinePolicy.canonicalSongID(song.id)] = song
                        byID[song.id] = song
                    }
                }
            }
        }
        for id in ids where byID[id] == nil {
            if let idx = inlineByID[id] { byID[id] = inlineSongs[idx] }
        }
        return ids.compactMap { byID[$0] }
    }

    /// Lightweight `(existingIDs, songIDsByServerSongID)` for Subsonic/Navidrome ID carry-over
    /// without materializing whole-source `[Song]`.
    nonisolated func subsonicIdentityContext(
        isSubsonicFamily: Bool,
        isCancelled: () -> Bool = { false }
    ) -> (existingIDs: Set<String>, songIDsByServerSongID: [String: String]) {
        guard isSubsonicFamily else { return ([], [:]) }
        var existingIDs = Set<String>()
        var entries: [(String, String)] = []
        if let catalog, let rows = try? catalog.scanSourceIdentities(sourceID: sourceID, isCancelled: isCancelled) {
            existingIDs.reserveCapacity(rows.count + inlineSongs.count)
            entries.reserveCapacity(rows.count + inlineSongs.count)
            for row in rows {
                existingIDs.insert(TVScanPipelinePolicy.canonicalSongID(row.id))
                entries.append((row.id, row.filePath))
            }
        }
        for song in inlineSongs {
            existingIDs.insert(TVScanPipelinePolicy.canonicalSongID(song.id))
            entries.append((song.id, song.filePath))
        }
        let carried = SubsonicSongIdentityCarryPolicy.songIDsByServerSongID(
            entries: entries,
            matching: nil,
            canonicalID: { NavidromeCanonicalIDPolicy.canonicalID($0) }
        )
        return (existingIDs, carried)
    }

    nonisolated func songloftSignature(isCancelled: () -> Bool = { false }) throws -> TVSongloftBaseline.LocalSignature {
        var result = TVSongloftBaseline.LocalSignature()
        if let catalog {
            try catalog.forEachScanIdentityRevision(sourceID: sourceID) { row in
                if isCancelled() { return false }
                result.add(id: row.id, revision: row.revision)
                return true
            }
            if isCancelled() { throw CancellationError() }
            return result
        }
        for song in inlineSongs {
            if isCancelled() { throw CancellationError() }
            result.add(song)
        }
        return result
    }

    nonisolated func audiobookshelfDeltaRows(
        isCancelled: () -> Bool = { false }
    ) throws -> [LibraryCatalogAudiobookshelfScanRow] {
        if let catalog {
            return try catalog.scanAudiobookshelfDeltaRows(sourceID: sourceID, isCancelled: isCancelled)
        }
        return inlineSongs.map {
            LibraryCatalogAudiobookshelfScanRow(
                id: $0.id,
                filePath: $0.filePath,
                revision: $0.revision,
                albumTitle: $0.albumTitle
            )
        }
    }
}

/// Bounded temporary disk spool for server-catalog enrichment passes so streaming
/// scans (`Subsonic`/`Navidrome`) never hold a full-source `[Song]` array in RAM.
private final class TVEnrichmentSongSpool {
    private static let flushThresholdBytes = 256 * 1024

    let url: URL
    private var writeHandle: FileHandle?
    private var readHandle: FileHandle?
    private var buffer = Data()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private(set) var writtenCount = 0

    init(scanID: UUID) throws {
        let dir = FileManager.default.temporaryDirectory
        let fileURL = dir.appendingPathComponent("tv-enrichment-spool-\(scanID.uuidString).bin")
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        self.url = fileURL
        self.writeHandle = try FileHandle(forWritingTo: fileURL)
        self.buffer.reserveCapacity(Self.flushThresholdBytes)
    }

    func append(_ song: Song) throws {
        guard song.serverCatalogAlbum != nil else { return }
        try autoreleasepool {
            let payload = try encoder.encode(song)
            guard payload.count <= Int(UInt32.max) else { return }
            var length = UInt32(payload.count).littleEndian
            withUnsafeBytes(of: &length) { buffer.append(contentsOf: $0) }
            buffer.append(payload)
            writtenCount += 1
            if buffer.count >= Self.flushThresholdBytes {
                try flush()
            }
        }
    }

    func flush() throws {
        guard !buffer.isEmpty, let writeHandle else { return }
        try writeHandle.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    func finishWriting() throws {
        try flush()
        try writeHandle?.close()
        writeHandle = nil
        buffer.removeAll(keepingCapacity: false)
    }

    func openForReading() throws {
        try finishWriting()
        guard writtenCount > 0 else { return }
        readHandle = try FileHandle(forReadingFrom: url)
    }

    func nextSong() throws -> Song? {
        guard let readHandle else { return nil }
        return try autoreleasepool {
            guard let header = try readHandle.read(upToCount: 4), header.count == 4 else {
                return nil
            }
            let length = header.withUnsafeBytes { raw -> Int in
                Int(UInt32(littleEndian: raw.loadUnaligned(as: UInt32.self)))
            }
            guard length > 0,
                  let payload = try readHandle.read(upToCount: length),
                  payload.count == length else {
                return nil
            }
            return try decoder.decode(Song.self, from: payload)
        }
    }

    func cleanup() {
        try? writeHandle?.close()
        writeHandle = nil
        try? readHandle?.close()
        readHandle = nil
        buffer.removeAll(keepingCapacity: false)
        try? FileManager.default.removeItem(at: url)
    }

    deinit {
        cleanup()
    }
}

extension TVSourceScanner {
    /// Streams a connector catalog directly into `onSong` without accumulating a
    /// full-source `[Song]` array in RAM. Connectors requiring post-walk
    /// `ServerCatalogEnrichingConnector` reconciliation spool only album-tagged
    /// tracks to a temporary file and stream them back one-by-one.
    func collectCatalogStreaming(
        from connector: any SongScanningConnector,
        onSong: (Song) async throws -> Void
    ) async throws {
        try await connector.connect()
        defer { Task { await connector.disconnect() } }
        let enrichmentProvider = connector as? any ServerCatalogEnrichingConnector
        let enrichmentScanID = UUID()
        let revision = enrichmentProvider == nil
            ? nil
            : try? await (connector as? any ResumablePagedSongCatalogConnector)?.stableSongCatalogRevision()
        try await enrichmentProvider?.beginCatalogEnrichment(scanID: enrichmentScanID, revision: revision)
        defer { Task { await enrichmentProvider?.endCatalogEnrichment(scanID: enrichmentScanID) } }
        let spool = enrichmentProvider != nil ? try TVEnrichmentSongSpool(scanID: enrichmentScanID) : nil
        defer { spool?.cleanup() }
        for try await scanned in try await connector.scanSongs(from: "/") {
            try Task.checkCancellation()
            try spool?.append(scanned.song)
            try await onSong(scanned.song)
        }
        try spool?.finishWriting()
        if let enrichment = try await enrichmentProvider?.finishCatalogEnrichment(scanID: enrichmentScanID, progress: nil),
           !enrichment.albums.isEmpty,
           let spool {
            try spool.openForReading()
            while let song = try spool.nextSong() {
                try Task.checkCancellation()
                let enriched = enrichment.applying(to: song)
                if enriched != song {
                    try await onSong(enriched)
                }
            }
        }
        if let driftReporter = connector as? any CatalogDriftReportingConnector,
           await driftReporter.takeCatalogDriftObservation() {
            catalogDriftObserved = true
        }
    }
}
#endif
