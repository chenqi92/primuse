import Foundation
import os
import PrimuseKit

// MARK: - 带歌的整库快照(iCloud 整库上传、Apple TV 直传)从曲库目录现场导出

extension MusicLibrary {
    enum PortableSnapshotExport: Sendable {
        case snapshot(Data)
        case tooLarge(songCount: Int)
        case unavailable
    }

    func portableSnapshotIncludingSongs(byteLimit: Int) async -> PortableSnapshotExport {
        guard !persistenceBlockedByCorruption else { return .unavailable }
        return await portableSnapshotFromTheCatalog(byteLimit: byteLimit)
    }

    #if DEBUG
    /// 测试:导出列过几次整库的行号(数一数就知道超限的那几次不列)。
    nonisolated static let catalogExportRowidListingsForTesting = OSAllocatedUnfairLock(initialState: 0)
    #endif

    /// 开始导出时在主线程上记下的(不读目录):读完目录回到主线程,据此判断这段时间里曲库有没有动。
    private struct CatalogExportStart: Sendable {
        let sequence: UInt64
        let exclusionRevision: UInt64
        let tombstoneRevision: UInt64
        /// 本机移除过、还留着整首的歌(`retainedSnapshotCandidates`)。
        // crash-pattern: allow library-array-property 与 deviceLocalExcludedSongsByID 同一批(本机移除过的那几首),导出完就丢
        let retainedCandidates: [Song]
        /// 有本机移除的歌:要知道哪些源有歌(给排除检查配源的身份前缀)。
        let readsSourceIDs: Bool
    }

    /// 在主线程外从目录读的:修订号、留着的那几首在目录里的行、有歌的源。
    private struct CatalogExportStartRead: Sendable {
        let revision: Int64
        let retainedRows: Result<[Song?], Error>?
        let sourceIDs: [String]?
    }

    private func portableSnapshotFromTheCatalog(byteLimit: Int) async -> PortableSnapshotExport {
        let started = ContinuousClock.now
        for attempt in 1...3 {
            guard exportsWithoutTheSongModel, let lookup = lookupOutsideTheModel else { return .unavailable }
            let writes = lookup.pendingWrites
            if writes.pendingCount > 0 || !writes.answersLikeMemory {
                guard await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(5)) else {
                    plog("☁️ whole-library export from the catalog unavailable: catalog writes not acknowledged within 5 s")
                    return .unavailable
                }
            }
            guard exportsWithoutTheSongModel, writes.pendingCount == 0, writes.answersLikeMemory else { return .unavailable }
            // 修订号、留着的歌在不在目录里、有歌的源:在主线程外读。读连接池只有两条,被整库的活占着时主线程会在这里干等
            // (真机 40 万首退到后台时 6.4 秒)。读完回到主线程,这段时间里没有新的写、本机移除表也没动,才接着用。
            let start = CatalogExportStart(
                sequence: writes.lastSequence, exclusionRevision: deviceLocalExclusionRevision,
                tombstoneRevision: deletedSongIdentitiesRevision, retainedCandidates: retainedSnapshotCandidates(),
                readsSourceIDs: !deviceLocalExcludedSongIdentities.isEmpty
            )
            let catalog = lookup.catalog
            let read = await Task.detached(priority: .userInitiated) { Self.readCatalogExportStart(start, lookup: lookup) }.value
            guard exportsWithoutTheSongModel, let current = lookupOutsideTheModel, current.catalog === catalog,
                  current.pendingWrites === writes, writes.pendingCount == 0, writes.answersLikeMemory,
                  writes.lastSequence == start.sequence, deviceLocalExclusionRevision == start.exclusionRevision,
                  deletedSongIdentitiesRevision == start.tombstoneRevision else {
                plog("☁️ whole-library export from the catalog started over: the library moved while the catalog was read attempt=\(attempt)")
                continue
            }
            guard let read, let retained = retainedSongs(start, read: read) else { return .unavailable }
            let revisionAtStart = read.revision
            let head = makeSnapshot(songs: [], separateSongStore: false)
            let exclusions = deviceLocalExcludedSongIdentities
            var prefixes: [String: String] = [:]
            for sourceID in read.sourceIDs ?? [] { prefixes[sourceID] = sourceIdentityResolver?(sourceID) }
            let isExcluded = Self.deviceExclusionCheck(exclusions: exclusions, prefixes: prefixes)
            #if DEBUG
            let pageHook = catalogExportPageDidEncodeForTesting
            #else
            let pageHook: (@Sendable (Int) -> Void)? = nil
            #endif
            let outcome = await Task.detached(priority: .userInitiated) {
                Self.exportFromTheCatalog(
                    head: head, catalog: catalog, retained: retained, byteLimit: byteLimit, isExcluded: isExcluded,
                    pageHook: pageHook
                )
            }.value
            guard let outcome else { return .unavailable }
            guard outcome.revision == revisionAtStart else {
                plog("☁️ whole-library export from the catalog started over: the catalog moved from revision "
                     + "\(revisionAtStart) to \(outcome.revision) before it was read attempt=\(attempt)")
                continue
            }
            let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
            let attempts = attempt > 1 ? " attempts=\(attempt)" : ""
            switch outcome.export {
            case .snapshot(let data):
                plog("☁️ whole-library snapshot exported from the catalog bytes=\(data.count) revision=\(outcome.revision) ms=\(elapsed)\(attempts)")
            case .tooLarge(let count):
                plog("☁️ whole-library snapshot from the catalog too large songs=\(count) ms=\(elapsed)\(attempts)")
            case .unavailable: break
            }
            return outcome.export
        }
        plog("☁️ whole-library export from the catalog unavailable: the catalog kept changing (3 attempts)")
        return .unavailable
    }

    private nonisolated static func readCatalogExportStart(
        _ start: CatalogExportStart, lookup: LibraryCatalogSongLookup
    ) -> CatalogExportStartRead? {
        guard let revision = try? lookup.catalog.revision() else { return nil }
        let candidates = start.retainedCandidates
        return CatalogExportStartRead(
            revision: revision,
            retainedRows: candidates.isEmpty ? nil : Result { try lookup.songs(ids: candidates.map(\.id)) },
            sourceIDs: start.readsSourceIDs ? (try? lookup.catalog.songCountsBySource(.everything)).map { Array($0.keys) } : nil
        )
    }

    /// 快照带着的本机移除过的歌(同 `retainedSongsForSnapshotOutsideTheModel`,行已经在主线程外读好);目录读失败为 nil。
    private func retainedSongs(_ start: CatalogExportStart, read: CatalogExportStartRead) -> [Song]? {
        switch read.retainedRows {
        case nil:
            return start.retainedCandidates
        case .success(let rows)?:
            return Self.songsStillRetained(start.retainedCandidates, stored: admittingStoredSongs(rows))
        case .failure(let error)?:
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    private enum CatalogExportError: Error { case rowsChanged, unexpectedHead, excludedRow }

    nonisolated static func deviceExclusionCheck(
        exclusions: Set<String>, prefixes: [String: String]
    ) -> (@Sendable (Song) -> Bool)? {
        guard !exclusions.isEmpty else { return nil }
        return { @Sendable song in
            let verdict = LibrarySongAdmissionPolicy.verdict(
                for: song, prefix: prefixes[song.sourceID], tombstones: [], deviceExclusions: exclusions
            )
            return verdict == .blockedByDeviceExclusion
        }
    }

    /// 在目录的一个版本里编完(`readingOneVersion`),连同那个版本的修订号;读失败为 nil。
    private nonisolated static func exportFromTheCatalog(
        head: Snapshot, catalog: LibraryCatalog, retained: [Song], byteLimit: Int, isExcluded: (@Sendable (Song) -> Bool)?,
        pageHook: (@Sendable (Int) -> Void)?
    ) -> (export: PortableSnapshotExport, revision: Int64)? {
        // 第 0 页:读事务开始之前(测试在这里插一笔先于读事务落进目录的写)。
        pageHook?(0)
        do {
            let (export, revision) = try catalog.readingOneVersion { read in
                try encodePortableSnapshotFromTheCatalog(
                    head: head, read: read, retained: retained, byteLimit: byteLimit, isExcluded: isExcluded,
                    pageHook: pageHook
                )
            }
            return (export, revision)
        } catch {
            plog("☁️ export from the catalog failed: \(error)")
            return nil
        }
    }

    /// 同 `encodePortableSnapshot`(抽样估大小,再 `encodeSnapshotForDisk` 的「最后一个键接数组」),只是歌不在一个
    /// 数组里:按目录(同一个版本)的行号列表一页一页取。抽样的下标与装好时相同(歌的总数相同、同一个步长)。
    /// 先数一数(`songCountPastTheLimit`):光凭首数就超过上限时不列行号、不抽样,直接答超限。
    private nonisolated static func encodePortableSnapshotFromTheCatalog(
        head: Snapshot,
        read: LibraryCatalogVersionRead,
        retained: [Song],
        byteLimit: Int,
        isExcluded: (@Sendable (Song) -> Bool)?,
        pageHook: (@Sendable (Int) -> Void)?,
        pageSize: Int = 1_000
    ) throws -> PortableSnapshotExport {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let count = try songCountPastTheLimit(read: read, retained: retained, byteLimit: byteLimit, encoder: encoder) {
            return .tooLarge(songCount: count)
        }
        let rowids = try read.rowids(.everything)
        #if DEBUG
        catalogExportRowidListingsForTesting.withLock { $0 += 1 }
        #endif
        let count = rowids.count + retained.count
        func rows(_ page: some Collection<Int32>) throws -> [Song] {
            let fetched = try read.songs(rowids: page)
            guard fetched.count == page.count else { throw CatalogExportError.rowsChanged }
            if let isExcluded, fetched.contains(where: isExcluded) { throw CatalogExportError.excludedRow }
            return fetched
        }
        if count > 0 {
            let step = max(1, count / 512)
            let sampled = Array(stride(from: 0, to: count, by: step))
            let catalogPositions = sampled.filter { $0 < rowids.count }
            let sampledRowids = catalogPositions.map { rowids[$0] }
            let sampledSongs = try rows(sampledRowids)
            var sampledRows: [Int32: Song] = [:]
            for (rowid, song) in zip(sampledRowids, sampledSongs) { sampledRows[rowid] = song }
            var sampledBytes = 0
            for index in sampled {
                let song = index < rowids.count ? sampledRows[rowids[index]] : retained[index - rowids.count]
                guard let song else { throw CatalogExportError.rowsChanged }
                sampledBytes += try encoder.encode(song).count + 1
            }
            let estimatedBytes = Double(sampledBytes) / Double(sampled.count) * Double(count)
            if estimatedBytes > Double(byteLimit) * 1.1 { return .tooLarge(songCount: count) }
        }
        let emptyArrayObject = try encoder.encode(head)
        let suffix = Data("\"songs\":[]}".utf8)
        guard emptyArrayObject.count > suffix.count, emptyArrayObject.suffix(suffix.count).elementsEqual(suffix),
              [UInt8(ascii: "{"), UInt8(ascii: ",")].contains(emptyArrayObject[emptyArrayObject.endIndex - suffix.count - 1])
        else { throw CatalogExportError.unexpectedHead }
        let output = LibraryCatalogExportOutput(head: Data(emptyArrayObject[..<(emptyArrayObject.endIndex - 2)]))
        var isFirst = true
        func append(_ songs: [Song]) throws -> Bool {
            guard !songs.isEmpty else { return true }
            let batch = try encoder.encode(songs)
            if !isFirst { output.append(UInt8(ascii: ",")) }
            output.append(batch[(batch.startIndex + 1)..<(batch.endIndex - 1)])
            isFirst = false
            return output.count <= byteLimit
        }
        var start = 0
        var page = 0
        while start < rowids.count {
            let end = min(start + pageSize, rowids.count)
            guard try autoreleasepool(invoking: { try append(rows(rowids[start..<end])) }) else {
                return .tooLarge(songCount: count)
            }
            page += 1
            pageHook?(page)
            start = end
        }
        var retainedStart = 0
        while retainedStart < retained.count {
            let end = min(retainedStart + pageSize, retained.count)
            guard try append(Array(retained[retainedStart..<end])) else { return .tooLarge(songCount: count) }
            retainedStart = end
        }
        output.append(contentsOf: Array("]}".utf8))
        return output.count <= byteLimit ? .snapshot(try output.finish()) : .tooLarge(songCount: count)
    }

    /// 光凭计数就知道导出一定超过 `byteLimit` 时返回首数(与列行号数出来的相同);下不了结论时 nil,照旧抽样估。
    ///
    /// 导出里每首歌至少占 `minimumEncodedSongBytes` 个字节加它的源 id、它的 id,歌与歌之间一个逗号;头和收尾的括号不算。
    /// 这是下限:真导出只会更大,所以这里说超限,原来那条路(抽样估或者一页页编到超过上限)也一定说超限。首数和每首的源 id
    /// 走覆盖索引数(几十万首几十毫秒),比列整库的行号(真机 40 万首 1 秒多,占着读连接)便宜;只有离上限不到一半时才再走
    /// id 索引加上 id 的字节数。
    nonisolated static func songCountPastTheLimit(
        read: LibraryCatalogVersionRead, retained: [Song], byteLimit: Int, encoder: JSONEncoder
    ) throws -> Int? {
        let inputs = try read.exportSizeInputs()
        let count = inputs.songCount + retained.count
        guard count > 0 else { return nil }
        let retainedKeyBytes = retained.reduce(0) { $0 + $1.sourceID.utf8.count + $1.id.utf8.count }
        let perSong = try minimumEncodedSongBytes(encoder)
        var floor = count * perSong + (count - 1) + inputs.sourceIDBytes + retainedKeyBytes
        if floor > byteLimit { return count }
        guard floor > byteLimit / 2 else { return nil }
        floor += try read.songIDBytes()
        return floor > byteLimit ? count : nil
    }

    /// 一首歌至少编成多少字节:`Song.encode(to:)` 每首都写的八个键(id、标题、时长、格式、路径、源、大小、加入时间),字符串
    /// 都是空的、数都是 0、格式取最短的那个名字。用导出同一个编码器(同样的日期写法)编一首这样的歌量出来。
    nonisolated static func minimumEncodedSongBytes(_ encoder: JSONEncoder) throws -> Int {
        let shortest = AudioFormat.allCases.min { $0.rawValue.utf8.count < $1.rawValue.utf8.count } ?? .mp3
        let song = Song(
            id: "", title: "", duration: 0, fileFormat: shortest, filePath: "", sourceID: "", fileSize: 0,
            dateAdded: Date(timeIntervalSinceReferenceDate: 0)
        )
        return try encoder.encode(song).count
    }
}
