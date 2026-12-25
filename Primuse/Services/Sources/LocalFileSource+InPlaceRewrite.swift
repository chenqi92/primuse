import CryptoKit
import Foundation
import PrimuseKit

/// 只拿到文件本身的权限(单独添加的文件),或者文件夹里不让新建文件时,改写音频文件的做法:
/// 协调写入,从头覆盖,最后截断到新长度并落盘,不先把文件截成 0。
///
/// 任何一步出错都不丢用户的原文件:
/// - 写之前先看空间,新内容和备份都放得下才动手,不够就报错,文件不动。
/// - 备份放在 Application Support 下的专用目录(不是临时目录、不是缓存),写完并回读核对通过才删。
/// - 写入或核对失败就从备份放回,放回后再核对一次。
/// - 放回也失败:备份留着,记一笔待恢复(文件书签、备份、原来的大小与修改时间),报错说清楚;
///   下次用到这个音乐源时自动放回。
enum InPlaceFileRewrite {
    /// 测试用:模拟写到一半出错、放回也出错、空间不够、或出错时卷离线读不到损坏快照。
    struct FaultInjection: Sendable {
        var failWriteAfterBytes: Int64?
        var failRestore: Bool
        var availableCapacity: Int64?
        var omitDamagedSnapshot: Bool

        init(
            failWriteAfterBytes: Int64? = nil,
            failRestore: Bool = false,
            availableCapacity: Int64? = nil,
            omitDamagedSnapshot: Bool = false
        ) {
            self.failWriteAfterBytes = failWriteAfterBytes
            self.failRestore = failRestore
            self.availableCapacity = availableCapacity
            self.omitDamagedSnapshot = omitDamagedSnapshot
        }
    }

    enum Failure: LocalizedError, Equatable {
        /// 空间不够,文件没动。
        case insufficientSpace(needed: Int64, available: Int64)
        /// 写的时候出错,原文件已经放回并核对过。
        case restored(detail: String)
        /// 写的时候出错,放回也没成;备份留着,下次自动放回。
        case backupKept(detail: String)

        var errorDescription: String? {
            switch self {
            case .insufficientSpace(let needed, let available):
                return String(
                    format: String(localized: "save_location_rewrite_no_space_format"),
                    ByteCountFormatter.string(fromByteCount: needed, countStyle: .file),
                    ByteCountFormatter.string(fromByteCount: max(0, available), countStyle: .file)
                )
            case .restored:
                return String(localized: "save_location_rewrite_restored")
            case .backupKept:
                return String(localized: "save_location_rewrite_backup_kept")
            }
        }
    }

    /// 放回失败时记下的一笔。
    struct PendingRestore: Codable, Sendable, Equatable {
        let id: String
        let sourceID: String
        let filePath: String
        let fileBookmark: Data?
        let backupFileName: String
        let originalSize: Int64
        let originalModified: Date?
        let originalSHA256: String
        /// 出错之后文件的样子:之后又变了,说明别处已经放上了新的完整版本,不去覆盖。
        let damagedSize: Int64?
        let damagedModified: Date?
        let createdAt: Date
        /// 尝试写入的目标文件摘要(可选,兼容旧版待恢复记录):无损坏快照时用来证明目标文件确属本次失败写入。
        let attemptedWriteSHA256: String?
        let attemptedWritePrefixSHA256: String?
        let attemptedWritePrefixByteCount: Int?
        let damagedSHA256: String?

        init(
            id: String,
            sourceID: String,
            filePath: String,
            fileBookmark: Data?,
            backupFileName: String,
            originalSize: Int64,
            originalModified: Date?,
            originalSHA256: String,
            damagedSize: Int64?,
            damagedModified: Date?,
            createdAt: Date,
            attemptedWriteSHA256: String? = nil,
            attemptedWritePrefixSHA256: String? = nil,
            attemptedWritePrefixByteCount: Int? = nil,
            damagedSHA256: String? = nil
        ) {
            self.id = id
            self.sourceID = sourceID
            self.filePath = filePath
            self.fileBookmark = fileBookmark
            self.backupFileName = backupFileName
            self.originalSize = originalSize
            self.originalModified = originalModified
            self.originalSHA256 = originalSHA256
            self.damagedSize = damagedSize
            self.damagedModified = damagedModified
            self.createdAt = createdAt
            self.attemptedWriteSHA256 = attemptedWriteSHA256
            self.attemptedWritePrefixSHA256 = attemptedWritePrefixSHA256
            self.attemptedWritePrefixByteCount = attemptedWritePrefixByteCount
            self.damagedSHA256 = damagedSHA256
        }
    }

    private enum EntryRestoreOutcome {
        case restored
        case finishedWithoutRestore
        case keepForRetry
    }

    private static let attemptedWritePrefixLimit = 64 * 1024

    static var defaultBackupDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("WritebackBackups", isDirectory: true)
    }

    private static let lock = NSLock()

    static func rewrite(
        _ destination: URL,
        with source: URL,
        sourceID: String,
        backupDirectory: URL = defaultBackupDirectory,
        faults: FaultInjection = FaultInjection()
    ) throws {
        let newSize = Int64(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        plog("Rewrite in place: begin name=\(destination.lastPathComponent) bytes=\(newSize)")
        try FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        var coordinationError: NSError?
        var outcome: Result<Void, any Error> = .success(())
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: destination,
            options: [],
            error: &coordinationError
        ) { url in
            outcome = Result {
                try rewriteCoordinated(
                    url,
                    with: source,
                    newSize: newSize,
                    sourceID: sourceID,
                    backupDirectory: backupDirectory,
                    faults: faults
                )
            }
        }
        if let coordinationError {
            plog("⚠️ Rewrite in place: coordination failed, file untouched: \(coordinationError.localizedDescription)")
            throw coordinationError
        }
        try outcome.get()
    }

    private static func rewriteCoordinated(
        _ url: URL,
        with source: URL,
        newSize: Int64,
        sourceID: String,
        backupDirectory: URL,
        faults: FaultInjection
    ) throws {
        let fileManager = FileManager.default
        let original = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let originalSize = Int64(original.fileSize ?? 0)
        if let free = faults.availableCapacity ?? availableCapacity(at: url.deletingLastPathComponent()),
           free < newSize {
            plog("⚠️ Rewrite in place: not enough space beside the file need=\(newSize) free=\(free), file untouched")
            throw Failure.insufficientSpace(needed: newSize, available: free)
        }
        if let free = faults.availableCapacity ?? availableCapacity(at: backupDirectory), free < originalSize {
            plog("⚠️ Rewrite in place: not enough space for the backup need=\(originalSize) free=\(free), file untouched")
            throw Failure.insufficientSpace(needed: originalSize, available: free)
        }
        let backupName = UUID().uuidString + "." + (url.pathExtension.isEmpty ? "bak" : url.pathExtension)
        let backup = backupDirectory.appendingPathComponent(backupName)
        try fileManager.copyItem(at: url, to: backup)
        let preWriteBookmark = fileBookmark(for: url)
        let originalSHA = try SHA256FileDigest.hexDigest(at: backup)
        let expectedSHA = try SHA256FileDigest.hexDigest(at: source)
        let attemptedPrefix = distinctAttemptedWritePrefix(
            source: source,
            backup: backup,
            newSize: newSize,
            originalSize: originalSize
        )
        plog("Rewrite in place: backup made bytes=\(originalSize)")
        do {
            try overwrite(url, with: source, length: newSize, failAfterBytes: faults.failWriteAfterBytes)
            guard try SHA256FileDigest.hexDigest(at: url) == expectedSHA else {
                throw EmbeddedMetadataWritebackSourceError.remoteVerificationFailed
            }
            try? fileManager.removeItem(at: backup)
            plog("Rewrite in place: written and read back, backup removed")
        } catch {
            plog("⚠️ Rewrite in place: write failed, putting the original back: \(error.localizedDescription)")
            do {
                if faults.failRestore { throw CocoaError(.fileWriteUnknown) }
                try overwrite(url, with: backup, length: originalSize, failAfterBytes: nil)
                guard try SHA256FileDigest.hexDigest(at: url) == originalSHA else {
                    throw EmbeddedMetadataWritebackSourceError.remoteVerificationFailed
                }
                try? fileManager.removeItem(at: backup)
                plog("Rewrite in place: original put back and read back")
            } catch let restoreError {
                let damaged: URLResourceValues?
                let damagedSHA256: String?
                if faults.omitDamagedSnapshot {
                    damaged = nil
                    damagedSHA256 = nil
                } else {
                    var probe = url
                    probe.removeAllCachedResourceValues()
                    damaged = try? probe.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    damagedSHA256 = try? SHA256FileDigest.hexDigest(at: url)
                }
                record(PendingRestore(
                    id: UUID().uuidString,
                    sourceID: sourceID,
                    filePath: url.path,
                    fileBookmark: preWriteBookmark ?? fileBookmark(for: url),
                    backupFileName: backupName,
                    originalSize: originalSize,
                    originalModified: original.contentModificationDate,
                    originalSHA256: originalSHA,
                    damagedSize: damaged?.fileSize.map(Int64.init),
                    damagedModified: damaged?.contentModificationDate,
                    createdAt: Date(),
                    attemptedWriteSHA256: expectedSHA,
                    attemptedWritePrefixSHA256: attemptedPrefix?.sha256,
                    attemptedWritePrefixByteCount: attemptedPrefix?.byteCount,
                    damagedSHA256: damagedSHA256
                ), in: backupDirectory)
                plog("⚠️ Rewrite in place: putting the original back failed (\(restoreError.localizedDescription)); "
                    + "backup kept name=\(backupName), will restore on next access")
                throw Failure.backupKept(detail: restoreError.localizedDescription)
            }
            throw Failure.restored(detail: error.localizedDescription)
        }
    }

    private static func distinctAttemptedWritePrefix(
        source: URL,
        backup: URL,
        newSize: Int64,
        originalSize: Int64
    ) -> (sha256: String, byteCount: Int)? {
        let prefixLength = Int(min(Int64(attemptedWritePrefixLimit), newSize))
        guard prefixLength > 0,
              let sourcePrefix = try? prefixHexDigest(at: source, byteCount: prefixLength) else {
            return nil
        }
        if originalSize < Int64(prefixLength) {
            return (sourcePrefix, prefixLength)
        }
        guard let originalPrefix = try? prefixHexDigest(at: backup, byteCount: prefixLength),
              originalPrefix != sourcePrefix else {
            return nil
        }
        return (sourcePrefix, prefixLength)
    }

    private static func prefixHexDigest(at url: URL, byteCount: Int) throws -> String? {
        guard byteCount > 0 else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var remaining = byteCount
        var totalRead = 0
        var digest = SHA256()
        while remaining > 0 {
            let chunk = try autoreleasepool { try handle.read(upToCount: remaining) } ?? Data()
            if chunk.isEmpty { break }
            digest.update(data: chunk)
            totalRead += chunk.count
            remaining -= chunk.count
        }
        guard totalRead == byteCount else { return nil }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 从头覆盖,写完截断到新长度,再落盘。
    private static func overwrite(_ url: URL, with source: URL, length: Int64, failAfterBytes: Int64?) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try output.seek(toOffset: 0)
        var written: Int64 = 0
        try input.forEachChunk { chunk in
            if let limit = failAfterBytes, written + Int64(chunk.count) > limit {
                let room = Int(max(0, limit - written))
                if room > 0 { try output.write(contentsOf: chunk.prefix(room)) }
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try output.write(contentsOf: chunk)
            written += Int64(chunk.count)
        }
        try output.truncate(atOffset: UInt64(max(0, length)))
        try output.synchronize()
    }

    private static func availableCapacity(at url: URL) -> Int64? {
        guard let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
        ]) else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values.volumeAvailableCapacity.map(Int64.init)
    }

    private static func fileBookmark(for url: URL) -> Data? {
        #if os(macOS)
        try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        try? url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }

    // MARK: 待恢复记录

    private static func pendingURL(in directory: URL) -> URL {
        directory.appendingPathComponent("pending-restores.json")
    }

    static func pendingRestores(in directory: URL = defaultBackupDirectory) -> [PendingRestore] {
        lock.withLock { load(directory) }
    }

    private static func load(_ directory: URL) -> [PendingRestore] {
        guard let data = try? Data(contentsOf: pendingURL(in: directory)) else { return [] }
        return (try? JSONDecoder().decode([PendingRestore].self, from: data)) ?? []
    }

    private static func save(_ entries: [PendingRestore], in directory: URL) {
        if entries.isEmpty {
            try? FileManager.default.removeItem(at: pendingURL(in: directory))
        } else if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: pendingURL(in: directory), options: .atomic)
        }
    }

    private static func record(_ entry: PendingRestore, in directory: URL) {
        lock.withLock {
            var entries = load(directory)
            entries.append(entry)
            save(entries, in: directory)
        }
    }

    /// 放回上次没放回的原文件。文件在那之后又被别处换过(相对已知损坏快照变化,或无快照时内容与原摘要一致),
    /// 说明已经安全,清理备份;找不到文件、读不到属性或缺少损坏快照无法证实安全时保留备份待下次再试。返回放回了几个。
    @discardableResult
    static func restorePending(
        sourceID: String,
        backupDirectory: URL = defaultBackupDirectory,
        currentPathResolver: ((String) -> URL?)? = nil
    ) -> Int {
        let entries = pendingRestores(in: backupDirectory).filter { $0.sourceID == sourceID }
        guard !entries.isEmpty else { return 0 }
        var finished: Set<String> = []
        var restored = 0
        for entry in entries {
            switch restoreEntry(entry, backupDirectory: backupDirectory, currentPathResolver: currentPathResolver) {
            case .restored:
                finished.insert(entry.id)
                restored += 1
            case .finishedWithoutRestore:
                finished.insert(entry.id)
            case .keepForRetry:
                continue
            }
        }
        if !finished.isEmpty {
            lock.withLock {
                save(load(backupDirectory).filter { !finished.contains($0.id) }, in: backupDirectory)
            }
        }
        return restored
    }

    private static func restoreEntry(
        _ entry: PendingRestore,
        backupDirectory: URL,
        currentPathResolver: ((String) -> URL?)?
    ) -> EntryRestoreOutcome {
        let backup = backupDirectory.appendingPathComponent(entry.backupFileName)
        guard FileManager.default.fileExists(atPath: backup.path) else {
            return .finishedWithoutRestore
        }
        let url = resolvedURL(entry, currentPathResolver: currentPathResolver)
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        guard (try? url.checkResourceIsReachable()) == true else {
            plog("Rewrite restore: file not reachable yet, keeping the backup name=\(entry.backupFileName)")
            return .keepForRetry
        }
        let currentValues = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let observed = currentValues?.fileSize.map {
            InPlaceFileRewriteRestorePolicy.ObservedTarget(
                size: Int64($0),
                modified: currentValues?.contentModificationDate
            )
        }
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: entry.originalSHA256,
            damagedSize: entry.damagedSize,
            damagedModified: entry.damagedModified,
            attemptedWriteSHA256: entry.attemptedWriteSHA256,
            attemptedWritePrefixSHA256: entry.attemptedWritePrefixSHA256,
            attemptedWritePrefixByteCount: entry.attemptedWritePrefixByteCount,
            damagedSHA256: entry.damagedSHA256
        )
        let decision = InPlaceFileRewriteRestorePolicy.decide(
            recorded: recorded,
            observed: observed,
            readTargetSHA256: { try? SHA256FileDigest.hexDigest(at: url) },
            readTargetPrefixSHA256: { count in
                try? prefixHexDigest(at: url, byteCount: count)
            }
        )
        switch decision {
        case .keepBackupForRetry:
            plog("Rewrite restore: keeping backup until target can be safely verified name=\(entry.backupFileName)")
            return .keepForRetry
        case .dropBackup:
            plog("Rewrite restore: target is intact or replaced since the failure, dropping the backup")
            try? FileManager.default.removeItem(at: backup)
            return .finishedWithoutRestore
        case .restoreFromBackup:
            var restoreError: (any Error)?
            var coordinationError: NSError?
            NSFileCoordinator(filePresenter: nil).coordinate(
                writingItemAt: url,
                options: [],
                error: &coordinationError
            ) { target in
                do {
                    try overwrite(target, with: backup, length: entry.originalSize, failAfterBytes: nil)
                    guard try SHA256FileDigest.hexDigest(at: target) == entry.originalSHA256 else {
                        throw EmbeddedMetadataWritebackSourceError.remoteVerificationFailed
                    }
                } catch {
                    restoreError = error
                }
            }
            if let coordinationError {
                plog("⚠️ Rewrite restore: coordination failed, will retry: \(coordinationError.localizedDescription)")
                return .keepForRetry
            }
            if let restoreError {
                plog("⚠️ Rewrite restore: putting the original back failed, will retry: \(restoreError.localizedDescription)")
                return .keepForRetry
            }
            try? FileManager.default.removeItem(at: backup)
            plog("Rewrite restore: original put back name=\(url.lastPathComponent)")
            return .restored
        }
    }

    private static func resolvedURL(_ entry: PendingRestore, currentPathResolver: ((String) -> URL?)?) -> URL {
        var bookmarkedURL: URL?
        if let data = entry.fileBookmark {
            var stale = false
            if let url = try? URL(
                resolvingBookmarkData: data,
                options: LocalBookmarkStore.bookmarkResolutionOptions,
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                let accessed = url.startAccessingSecurityScopedResource()
                let reachable = (try? url.checkResourceIsReachable()) == true
                if accessed { url.stopAccessingSecurityScopedResource() }
                if reachable { return url }
                bookmarkedURL = url
            }
        }
        let storedPathURL = URL(fileURLWithPath: entry.filePath)
        if (try? storedPathURL.checkResourceIsReachable()) == true {
            return storedPathURL
        }
        if let rebased = currentPathResolver?(entry.filePath),
           (try? rebased.checkResourceIsReachable()) == true {
            return rebased
        }
        return bookmarkedURL ?? currentPathResolver?(entry.filePath) ?? storedPathURL
    }
}
