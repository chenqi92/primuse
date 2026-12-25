#if os(tvOS)
import Foundation
import PrimuseKit
import SQLite3

enum TVPlaybackMetadataPolicy {
    static func supports(_ type: MusicSourceType) -> Bool {
        type == .local || [.smb, .nfs, .ftp, .sftp].contains(type)
            || TVMetadataReaderPool.resolvedStreamTypes.contains(type)
    }
}

private let inspectionSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private final class TVMetadataInspectionSQLiteIndex {
    private var db: OpaquePointer?

    init?(path: String) {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            self.db = nil
            return nil
        }
        sqlite3_busy_timeout(db, 3_000)
        let ddl = """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS tvInspectionRecord (
                k TEXT PRIMARY KEY,
                m TEXT NOT NULL,
                s TEXT,
                src TEXT
            );
            CREATE INDEX IF NOT EXISTS tvInspectionRecord_src ON tvInspectionRecord(src);
            CREATE TABLE IF NOT EXISTS tvInspectionMeta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """
        guard sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close_v2(db)
            self.db = nil
            return nil
        }
    }

    deinit { close() }

    func close() {
        guard let db else { return }
        sqlite3_close_v2(db)
        self.db = nil
    }

    func metaValue(forKey key: String) -> String? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT value FROM tvInspectionMeta WHERE key = ? LIMIT 1", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        sqlite3_bind_text(stmt, 1, key, -1, inspectionSQLiteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: ptr)
    }

    func setMeta(_ pairs: [(String, String)]) {
        guard let db, !pairs.isEmpty else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO tvInspectionMeta (key, value) VALUES (?, ?)", -1, &stmt, nil) == SQLITE_OK else {
            return
        }
        for (key, value) in pairs {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, key, -1, inspectionSQLiteTransient)
            sqlite3_bind_text(stmt, 2, value, -1, inspectionSQLiteTransient)
            _ = sqlite3_step(stmt)
        }
    }

    func count() -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM tvInspectionRecord", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    func entry(forKey key: String) -> TVMetadataInspectionStore.StoredEntry? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT m, s, src FROM tvInspectionRecord WHERE k = ? LIMIT 1", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        sqlite3_bind_text(stmt, 1, key, -1, inspectionSQLiteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let metadata = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
        let sidecars = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
        let src = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
        return TVMetadataInspectionStore.StoredEntry(metadata: metadata, sidecars: sidecars, src: src)
    }

    func upsert(_ batch: [String: TVMetadataInspectionStore.StoredEntry], clearingFirst: Bool = false) -> Bool {
        guard let db else { return false }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return false }
        if clearingFirst, sqlite3_exec(db, "DELETE FROM tvInspectionRecord", nil, nil, nil) != SQLITE_OK {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return false
        }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(
            db,
            "INSERT OR REPLACE INTO tvInspectionRecord (k, m, s, src) VALUES (?, ?, ?, ?)",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return false
        }
        for (key, entry) in batch {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, key, -1, inspectionSQLiteTransient)
            sqlite3_bind_text(stmt, 2, entry.metadata, -1, inspectionSQLiteTransient)
            if let sidecars = entry.sidecars {
                sqlite3_bind_text(stmt, 3, sidecars, -1, inspectionSQLiteTransient)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            if let src = entry.src {
                sqlite3_bind_text(stmt, 4, src, -1, inspectionSQLiteTransient)
            } else {
                sqlite3_bind_null(stmt, 4)
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                return false
            }
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return false
        }
        return true
    }

    func deleteSources(_ sourceIDs: Set<String>) -> Int {
        guard let db, !sourceIDs.isEmpty else { return 0 }
        let ids = Array(sourceIDs)
        var removed = 0
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return 0 }
        for start in stride(from: 0, to: ids.count, by: 400) {
            let chunk = Array(ids[start..<min(ids.count, start + 400)])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(
                db,
                "DELETE FROM tvInspectionRecord WHERE src IN (\(placeholders))",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                return 0
            }
            for (offset, id) in chunk.enumerated() {
                sqlite3_bind_text(stmt, Int32(offset + 1), id, -1, inspectionSQLiteTransient)
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                return 0
            }
            removed += Int(sqlite3_changes(db))
        }
        _ = sqlite3_exec(db, "COMMIT", nil, nil, nil)
        return removed
    }

    /// Streams all SQLite rows as a JSON object directly to disk without materializing `[String: StoredEntry]` in RAM.
    func streamJSONDictionary(to destinationURL: URL) throws -> Int {
        guard let db else { throw CocoaError(.fileWriteUnknown) }
        let tempURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".tv-inspections-\(UUID().uuidString).tmp")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        var bytesTotal = 0
        do {
            let handle = try FileHandle(forWritingTo: tempURL)
            defer { try? handle.close() }
            var buffer = Data()
            buffer.reserveCapacity(65_536)
            buffer.append(0x7B) // '{'
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "SELECT k, m, s, src FROM tvInspectionRecord", -1, &stmt, nil) == SQLITE_OK else {
                throw CocoaError(.fileWriteUnknown)
            }
            let encoder = JSONEncoder()
            var isFirst = true
            while sqlite3_step(stmt) == SQLITE_ROW {
                autoreleasepool {
                    guard let keyPtr = sqlite3_column_text(stmt, 0) else { return }
                    let key = String(cString: keyPtr)
                    let metadata = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                    let sidecars = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
                    let src = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
                    let entry = TVMetadataInspectionStore.StoredEntry(metadata: metadata, sidecars: sidecars, src: src)
                    guard let encodedKey = try? encoder.encode(key),
                          let encodedValue = try? encoder.encode(entry) else { return }
                    if !isFirst { buffer.append(0x2C) } // ','
                    isFirst = false
                    buffer.append(encodedKey)
                    buffer.append(0x3A) // ':'
                    buffer.append(encodedValue)
                }
                if buffer.count >= 65_536 {
                    try handle.write(contentsOf: buffer)
                    bytesTotal += buffer.count
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            buffer.append(0x7D) // '}'
            try handle.write(contentsOf: buffer)
            bytesTotal += buffer.count
            try handle.synchronize()
            try handle.close()
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: destinationURL)
            }
            return bytesTotal
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }
}

actor TVMetadataInspectionStore {
    static let shared = TVMetadataInspectionStore()

    struct StoredEntry: Codable, Equatable {
        let metadata: String
        let sidecars: String?
        let src: String?

        init(metadata: String, sidecars: String?, src: String? = nil) {
            self.metadata = metadata
            self.sidecars = sidecars
            self.src = src
        }
    }

    private struct ResidentSlot {
        var entry: StoredEntry
        var tick: UInt64
    }

    /// 追加文件里的一行:一首歌最新的记录。
    private struct Line: Codable {
        let k: String
        let m: String
        let s: String?
        let src: String?
    }

    /// 攒够这么多首就追加一次,不等定时器。
    static let batchSize = 16
    /// 追加文件至少攒到这么多行才并回整份;整份更大时按它的四分之一算。
    static let minimumLinesToCompact = 2_000
    /// Bounded hot LRU window kept in memory; larger catalogs spill to the SQLite sidecar index.
    static let defaultMaxResidentEntries = 2_048

    private let url: URL
    private let logURL: URL
    private let indexURL: URL
    private let flushDelay: Duration
    private let maxResidentEntries: Int

    private var isLoaded = false
    private var usesDiskIndex = false
    private var totalDiskEntryCount = 0
    private var backingStore: TVMetadataInspectionSQLiteIndex?
    private var resident: [String: ResidentSlot] = [:]
    private var accessCounter: UInt64 = 0
    /// Unflushed records waiting for the next batch append or compaction.
    private var pendingWrites: [String: StoredEntry] = [:]
    private var loggedLineCount = 0
    private var flushTask: Task<Void, Never>?
    private(set) var writeCount = 0
    private(set) var bytesWritten = 0
    nonisolated(unsafe) private var memoryPressureObserver: NSObjectProtocol?

    var residentEntryCount: Int { resident.count }

    init(
        url: URL? = nil,
        flushDelay: Duration = .seconds(10),
        maxResidentEntries: Int = TVMetadataInspectionStore.defaultMaxResidentEntries
    ) {
        self.flushDelay = flushDelay
        self.maxResidentEntries = max(16, maxResidentEntries)
        self.url = url ?? FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse/tv-metadata-inspections.json")
        self.logURL = self.url.appendingPathExtension("log")
        self.indexURL = self.url.appendingPathExtension("idx.sqlite")
        self.memoryPressureObserver = NotificationCenter.default.addObserver(
            forName: .primuseMemoryPressure,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { [weak self] in await self?.releaseMemoryCaches() }
        }
    }

    deinit {
        if let memoryPressureObserver {
            NotificationCenter.default.removeObserver(memoryPressureObserver)
        }
    }

    private func diskFingerprint() -> String {
        func stat(_ fileURL: URL) -> String {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else {
                return "missing"
            }
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(size):\(Int64((mtime * 1_000_000).rounded()))"
        }
        return "\(stat(url))|\(stat(logURL))"
    }

    private func removeSidecarFiles() {
        backingStore?.close()
        backingStore = nil
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(atPath: indexURL.path + suffix)
        }
    }

    /// 整份缺了只剩追加的(或反过来)也照用:每条都带着歌自己的签名,对不上的重读一次。
    /// 超过 `maxResidentEntries` 时一次性导入磁盘 SQLite 索引, 内存仅保留热窗口。
    private func ensureLoaded() {
        guard !isLoaded else { return }
        isLoaded = true
        let fm = FileManager.default
        let hasMain = fm.fileExists(atPath: url.path)
        let hasLog = fm.fileExists(atPath: logURL.path)
        guard hasMain || hasLog else {
            removeSidecarFiles()
            usesDiskIndex = false
            totalDiskEntryCount = 0
            loggedLineCount = 0
            return
        }
        let fp = diskFingerprint()
        if fm.fileExists(atPath: indexURL.path),
           let store = TVMetadataInspectionSQLiteIndex(path: indexURL.path),
           store.metaValue(forKey: "fp") == fp {
            backingStore = store
            usesDiskIndex = true
            totalDiskEntryCount = store.metaValue(forKey: "total").flatMap(Int.init) ?? store.count()
            loggedLineCount = store.metaValue(forKey: "logged").flatMap(Int.init) ?? 0
            return
        }
        autoreleasepool {
            let decoder = JSONDecoder()
            var loaded = (try? Data(contentsOf: url))
                .flatMap { try? decoder.decode([String: StoredEntry].self, from: $0) } ?? [:]
            var parsedLogLines = 0
            if let log = try? Data(contentsOf: logURL) {
                for bytes in log.split(separator: 0x0A) {
                    parsedLogLines += 1
                    // 写到一半被结束的那一行读不懂,跳过;它之后的一批另起一行,不受影响。
                    guard let line = try? decoder.decode(Line.self, from: bytes) else { continue }
                    loaded[line.k] = StoredEntry(metadata: line.m, sidecars: line.s, src: line.src)
                }
            }
            loggedLineCount = parsedLogLines
            totalDiskEntryCount = loaded.count
            if loaded.count <= maxResidentEntries {
                removeSidecarFiles()
                usesDiskIndex = false
                resident.removeAll(keepingCapacity: false)
                resident.reserveCapacity(loaded.count)
                for (key, entry) in loaded {
                    accessCounter &+= 1
                    resident[key] = ResidentSlot(entry: entry, tick: accessCounter)
                }
            } else {
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let store = TVMetadataInspectionSQLiteIndex(path: indexURL.path),
                   store.upsert(loaded, clearingFirst: true) {
                    store.setMeta([
                        ("fp", fp),
                        ("total", String(loaded.count)),
                        ("logged", String(parsedLogLines)),
                    ])
                    backingStore = store
                    usesDiskIndex = true
                    resident.removeAll(keepingCapacity: false)
                    resident.reserveCapacity(maxResidentEntries)
                    for (key, entry) in loaded.prefix(maxResidentEntries) {
                        accessCounter &+= 1
                        resident[key] = ResidentSlot(entry: entry, tick: accessCounter)
                    }
                } else {
                    usesDiskIndex = false
                    for (key, entry) in loaded.prefix(maxResidentEntries) {
                        accessCounter &+= 1
                        resident[key] = ResidentSlot(entry: entry, tick: accessCounter)
                    }
                }
            }
        }
    }

    private func ensureDiskIndexInitializedForSpill() {
        guard !usesDiskIndex else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let store = TVMetadataInspectionSQLiteIndex(path: indexURL.path) else { return }
        // Only spill already-committed entries into SQLite before flush so uncommitted writes cannot survive a crash.
        var committed: [String: StoredEntry] = [:]
        committed.reserveCapacity(resident.count)
        for (key, slot) in resident where pendingWrites[key] == nil {
            committed[key] = slot.entry
        }
        guard store.upsert(committed, clearingFirst: true) else {
            store.close()
            return
        }
        backingStore = store
        usesDiskIndex = true
        totalDiskEntryCount = committed.count
    }

    private func insertResident(_ entry: StoredEntry, forKey key: String) {
        accessCounter &+= 1
        if resident[key] != nil {
            resident[key] = ResidentSlot(entry: entry, tick: accessCounter)
            return
        }
        if resident.count >= maxResidentEntries {
            // If any clean entry could be evicted before a disk index exists, spill committed state first.
            if !usesDiskIndex, resident.keys.contains(where: { pendingWrites[$0] == nil }) {
                ensureDiskIndexInitializedForSpill()
            }
            evictResidentEntries(downTo: max(1, maxResidentEntries - max(1, maxResidentEntries / 8)))
        }
        resident[key] = ResidentSlot(entry: entry, tick: accessCounter)
    }

    private func evictResidentEntries(downTo target: Int) {
        guard resident.count > target else { return }
        let removeCount = resident.count - target
        let oldest = resident.sorted { $0.value.tick < $1.value.tick }.prefix(removeCount)
        for (key, _) in oldest {
            resident.removeValue(forKey: key)
        }
    }

    private func currentEntry(forKey key: String) -> StoredEntry? {
        ensureLoaded()
        if let pending = pendingWrites[key] { return pending }
        if var slot = resident[key] {
            accessCounter &+= 1
            slot.tick = accessCounter
            resident[key] = slot
            return slot.entry
        }
        guard usesDiskIndex, let fromDisk = backingStore?.entry(forKey: key) else { return nil }
        insertResident(fromDisk, forKey: key)
        return fromDisk
    }

    private func stageEntry(_ entry: StoredEntry, forKey key: String) {
        pendingWrites[key] = entry
        insertResident(entry, forKey: key)
    }

    func isCurrent(_ song: Song, sidecars: SidecarDirectoryIndex<TVDirEntry>? = nil) async -> Bool {
        guard !SongContentMetadata.needsInspection(song) else { return false }
        guard let entry = currentEntry(forKey: key(song)), entry.metadata == signature(song) else { return false }
        let assets = MetadataAssetStore.shared
        if song.coverArtFileName == assets.expectedCoverFileName(for: song.id),
           await assets.cachedCoverData(forSongID: song.id) == nil { return false }
        if song.lyricsFileName == assets.expectedLyricsFileName(for: song.id),
           await assets.cachedLyrics(forSongID: song.id) == nil { return false }
        guard let sidecars else { return true }
        return entry.sidecars == Self.sidecarSignature(song, sidecars: sidecars)
    }

    func isCurrent(
        _ existing: Song,
        or reconciled: Song,
        sidecars: SidecarDirectoryIndex<TVDirEntry>? = nil
    ) async -> Bool {
        if await isCurrent(existing, sidecars: sidecars) { return true }
        return await isCurrent(reconciled, sidecars: sidecars)
    }

    /// 读完一首记一条。攒够一批就追加到文件末尾,不到一批的隔几秒也写下去,进程随时被结束最多重读这一批。
    func record(_ song: Song, sidecars: SidecarDirectoryIndex<TVDirEntry>? = nil, complete: Bool) {
        guard complete else { return }
        let id = key(song)
        let existing = currentEntry(forKey: id)
        let entry = StoredEntry(
            metadata: signature(song),
            sidecars: sidecars.map { Self.sidecarSignature(song, sidecars: $0) } ?? existing?.sidecars,
            src: song.sourceID
        )
        guard existing?.metadata != entry.metadata || existing?.sidecars != entry.sidecars else { return }
        stageEntry(entry, forKey: id)
        if pendingWrites.count.isMultiple(of: Self.batchSize) { return flush() }
        guard flushTask == nil else { return }
        flushTask = Task { [weak self, flushDelay] in
            do { try await Task.sleep(for: flushDelay) } catch { return }
            await self?.flushOnTimer()
        }
    }

    /// The committed scan index survives relaunch; replaying it needs no file reads.
    func observeCommittedIndex(sourceID: String, index: [String: SourceSyncIndexedItem]) {
        for item in index.values where !item.isDirectory {
            let observed = item.sidecarFingerprint ?? ""
            for songID in item.songIDs {
                let id = TVScanPipelinePolicy.hash32(sourceID + "\u{0}" + songID)
                guard currentEntry(forKey: id)?.sidecars != observed else { continue }
                stageEntry(StoredEntry(metadata: "", sidecars: observed, src: sourceID), forKey: id)
            }
        }
    }

    /// Drops resident LRU entries and closes the SQLite sidecar handle under memory pressure or background trim.
    func releaseMemoryCaches() {
        if !pendingWrites.isEmpty { flush() }
        resident.removeAll(keepingCapacity: false)
        backingStore?.close()
        backingStore = nil
        isLoaded = false
    }

    /// Removes inspection entries belonging to deleted or cleared sources from RAM and disk.
    func removeEntries(forSourceIDs sourceIDs: Set<String>) {
        guard !sourceIDs.isEmpty else { return }
        ensureLoaded()
        var removedCount = 0
        for (key, entry) in pendingWrites where entry.src.map(sourceIDs.contains) == true {
            pendingWrites.removeValue(forKey: key)
            removedCount += 1
        }
        for (key, slot) in resident where slot.entry.src.map(sourceIDs.contains) == true {
            resident.removeValue(forKey: key)
            removedCount += 1
        }
        if usesDiskIndex, let backingStore {
            removedCount += backingStore.deleteSources(sourceIDs)
            totalDiskEntryCount = backingStore.count()
        }
        guard removedCount > 0 else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let hasRemaining = usesDiskIndex ? (totalDiskEntryCount > 0 || !pendingWrites.isEmpty) : (!resident.isEmpty || !pendingWrites.isEmpty)
            if hasRemaining {
                try compact()
                pendingWrites.removeAll(keepingCapacity: false)
            } else {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: logURL)
                removeSidecarFiles()
                usesDiskIndex = false
                totalDiskEntryCount = 0
                loggedLineCount = 0
                pendingWrites.removeAll(keepingCapacity: false)
            }
        } catch {
            plog("⚠️ TV metadata inspection prune failed: \(error.localizedDescription)")
        }
    }

    private func flushOnTimer() {
        guard !Task.isCancelled else { return }
        flush()
    }

    /// 把还没落盘的几条追加上去。整源扫描收尾(含取消)与 App 进后台时也会调用:电视切走后进程很快被挂起,
    /// 不等定时器的话最后几秒读过的歌下次会重读一遍。没有新记录时什么都不写。
    func flush() {
        flushTask?.cancel()
        flushTask = nil
        guard !pendingWrites.isEmpty else { return }
        ensureLoaded()
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let estimatedTotal = usesDiskIndex
                ? max(totalDiskEntryCount, resident.count)
                : max(resident.count, pendingWrites.count)
            if loggedLineCount + pendingWrites.count > max(Self.minimumLinesToCompact, estimatedTotal / 4) {
                try compact()
            } else {
                try appendPending()
            }
            // 写不下去就留着,下一批再试。
            pendingWrites.removeAll(keepingCapacity: false)
        } catch {
            plog("⚠️ TV metadata inspections not saved: \(error.localizedDescription)")
        }
    }

    /// 前后各一个换行:上一次写到一半的残行不会和这一批连在一起。
    private func appendPending() throws {
        let encoder = JSONEncoder()
        var chunk = Data([0x0A])
        for (key, entry) in pendingWrites {
            chunk.append(try encoder.encode(Line(k: key, m: entry.metadata, s: entry.sidecars, src: entry.src)))
            chunk.append(0x0A)
        }
        if !FileManager.default.fileExists(atPath: logURL.path) { try Data().write(to: logURL) }
        let handle = try FileHandle(forWritingTo: logURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: chunk)
        loggedLineCount += pendingWrites.count
        writeCount += 1
        bytesWritten += chunk.count

        if usesDiskIndex, let backingStore, backingStore.upsert(pendingWrites) {
            totalDiskEntryCount = backingStore.count()
            backingStore.setMeta([
                ("fp", diskFingerprint()),
                ("total", String(totalDiskEntryCount)),
                ("logged", String(loggedLineCount)),
            ])
        } else {
            totalDiskEntryCount = max(totalDiskEntryCount, resident.count)
        }
    }

    /// 并成一份新的整份,再丢掉追加的。两步之间被结束也没关系:追加的重放一遍,内容不比整份新。
    private func compact() throws {
        let shouldUseDiskIndex = usesDiskIndex || (resident.count + pendingWrites.count) > maxResidentEntries
        if shouldUseDiskIndex {
            if !usesDiskIndex {
                ensureDiskIndexInitializedForSpill()
            }
            if let backingStore {
                var toUpsert = pendingWrites
                if !usesDiskIndex {
                    for (key, slot) in resident where toUpsert[key] == nil {
                        toUpsert[key] = slot.entry
                    }
                }
                if !toUpsert.isEmpty {
                    _ = backingStore.upsert(toUpsert)
                }
                let written = try backingStore.streamJSONDictionary(to: url)
                try? FileManager.default.removeItem(at: logURL)
                loggedLineCount = 0
                writeCount += 1
                bytesWritten += written
                totalDiskEntryCount = backingStore.count()
                backingStore.setMeta([
                    ("fp", diskFingerprint()),
                    ("total", String(totalDiskEntryCount)),
                    ("logged", "0"),
                ])
                evictResidentEntries(downTo: maxResidentEntries)
                return
            }
        }
        var snapshot: [String: StoredEntry] = [:]
        snapshot.reserveCapacity(resident.count + pendingWrites.count)
        for (key, slot) in resident { snapshot[key] = slot.entry }
        for (key, entry) in pendingWrites { snapshot[key] = entry }
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.removeItem(at: logURL)
        loggedLineCount = 0
        totalDiskEntryCount = snapshot.count
        writeCount += 1
        bytesWritten += data.count
    }

    private func key(_ song: Song) -> String {
        TVScanPipelinePolicy.hash32(song.sourceID + "\u{0}" + song.id)
    }

    private func signature(_ song: Song) -> String {
        // Include the inspected values as well as byte identity: a crash before
        // the library write, snapshot replacement, or a newer reader must retry.
        var inspected = song
        inspected.albumID = nil
        inspected.artistID = nil
        inspected.titlePinyin = nil
        inspected.artistPinyin = nil
        inspected.albumPinyin = nil
        inspected.dateAdded = .distantPast
        inspected.serverPlayCount = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = (try? encoder.encode(inspected)) ?? Data()
        return TVScanPipelinePolicy.hash32("\(Self.parserVersion(for: song)):" + data.base64EncodedString())
    }

    /// 旧记录可能把缺失的时长或年份记成已读。只让受影响的行重读一次，
    /// 确实没有年份的文件在新版本读完后仍可命中缓存。
    private static func parserVersion(for song: Song) -> Int {
        if song.fileFormat == .dsf, !song.duration.isFinite || song.duration <= 0 { return 2 }
        let canRecoverYear = song.fileFormat == .flac || (song.isCueTrack && !song.isDiscImageTrack)
        if canRecoverYear, (song.year ?? 0) <= 0, song.userMetadataEditedAt == nil { return 2 }
        return 1
    }

    private static func sidecarSignature(_ song: Song, sidecars: SidecarDirectoryIndex<TVDirEntry>) -> String {
        let basename = ((song.filePath as NSString).lastPathComponent as NSString).deletingPathExtension
        // CUE 虚拟分轨的歌词可能是按曲目分开的文件,名字和整轨不同名;把它们也
        // 算进来,后来补进目录的分轨歌词下次扫描才会被读到。没有这类文件的目录
        // 签名和以前完全一样,不会因为升级把所有 CUE 分轨重读一遍。
        return sidecars.snapshotFingerprint(
            selectedPaths: [
                sidecars.sameNameCover(basename: basename)?.path ?? sidecars.folderCover()?.path,
                sidecars.sameNameLyrics(basename: basename)?.path,
                sidecars.sameNameMusicVideo(basename: basename)?.path,
            ],
            includingCueTrackLyrics: song.isCueTrack
        ) ?? ""
    }
}

actor TVMetadataReadAudit {
    var failures = 0
    /// 这一段窗口里的远端请求统计,扫描器每读完一批歌取走一次打日志。
    private var window = TVScanReadStatistics()

    func failed() { failures += 1 }

    func requestCompleted(bytes: Int, seconds: Double) {
        window.recordRequest(bytes: bytes, seconds: seconds)
    }

    func requestFailed(_ error: any Error, seconds: Double) {
        failures += 1
        guard !(error is CancellationError) else { return }
        window.recordFailure(timedOut: (error as? URLError)?.code == .timedOut, seconds: seconds)
    }

    func takeWindow() -> TVScanReadStatistics {
        defer { window = TVScanReadStatistics() }
        return window
    }
}

struct TVAuditedMetadataReader: ByteRangeReader {
    let reader: any ByteRangeReader
    let audit: TVMetadataReadAudit

    func contentLength() async throws -> Int64 {
        do { return try await reader.contentLength() }
        catch { await audit.failed(); throw error }
    }
    func read(offset: Int64, length: Int64) async throws -> Data {
        let startedAt = ProcessInfo.processInfo.systemUptime
        do {
            let data = try await reader.read(offset: offset, length: length)
            await audit.requestCompleted(bytes: data.count,
                                         seconds: ProcessInfo.processInfo.systemUptime - startedAt)
            return data
        } catch {
            await audit.requestFailed(error, seconds: ProcessInfo.processInfo.systemUptime - startedAt)
            throw error
        }
    }
    func close() async { await reader.close() }
}
#endif
