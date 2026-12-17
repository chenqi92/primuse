import Darwin
import Foundation
import PrimuseKit

extension SourceManager {
    private static let quarantinedAudioCachePruneCheckInterval: TimeInterval = 6 * 60 * 60

    private struct QuarantinedRecordMetadataTimestamp: Decodable {
        let quarantinedAt: Date
    }

    /// 排入串行回收队列，自动淘汰超过保留期或同一源多余的历史隔离缓存，并续删上次中断的待删目录。
    func scheduleQuarantinedAudioCachePrune(priority: TaskPriority = .background) {
        lastQuarantinedAudioCachePruneAt = Date()
        let root = AudioCacheManager.quarantineDirectoryURL
        SourceCacheReclamationQueue.enqueue(priority: priority) {
            _ = await Self.pruneQuarantinedAudioCache(at: root)
        }
    }

    /// 回到前台时按节流间隔触发自动淘汰，覆盖长时间不重启的会话。
    func scheduleQuarantinedAudioCachePruneIfDue(
        now: Date = Date(),
        priority: TaskPriority = .background
    ) {
        if let last = lastQuarantinedAudioCachePruneAt,
           now.timeIntervalSince(last) < Self.quarantinedAudioCachePruneCheckInterval {
            return
        }
        lastQuarantinedAudioCachePruneAt = now
        let root = AudioCacheManager.quarantineDirectoryURL
        SourceCacheReclamationQueue.enqueue(priority: priority) {
            _ = await Self.pruneQuarantinedAudioCache(at: root)
        }
    }

    @discardableResult
    nonisolated static func pruneQuarantinedAudioCache(
        at root: URL,
        now: Date = Date()
    ) async -> (evictedRecords: Int, resumedStagedCount: Int) {
        let fileManager = FileManager.default
        guard let topEntries = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ) else {
            return (0, 0)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var stagedToDelete: [URL] = []
        var resumedStagedCount = 0
        var sourceDirectories: [URL] = []
        var records: [AudioCacheQuarantineRetentionPolicy.Record] = []
        var recordURLByID: [String: URL] = [:]

        for entry in topEntries {
            let name = entry.lastPathComponent
            if SourceFileCacheLayout.isStagedDeletion(entryName: name) {
                stagedToDelete.append(entry)
                resumedStagedCount += 1
                continue
            }
            guard !name.hasPrefix(".") else { continue }
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }

            sourceDirectories.append(entry)
            let sourceID = name
            guard let recordEntries = try? fileManager.contentsOfDirectory(
                at: entry,
                includingPropertiesForKeys: [
                    .isDirectoryKey,
                    .isSymbolicLinkKey,
                    .contentModificationDateKey,
                    .creationDateKey,
                ]
            ) else { continue }

            for recordURL in recordEntries {
                let recordName = recordURL.lastPathComponent
                if SourceFileCacheLayout.isStagedDeletion(entryName: recordName) {
                    stagedToDelete.append(recordURL)
                    resumedStagedCount += 1
                    continue
                }
                guard !recordName.hasPrefix(".") else { continue }
                let recordValues = try? recordURL.resourceValues(forKeys: [
                    .isDirectoryKey,
                    .isSymbolicLinkKey,
                    .contentModificationDateKey,
                    .creationDateKey,
                ])
                guard recordValues?.isDirectory == true,
                      recordValues?.isSymbolicLink != true else { continue }

                let metadataURL = recordURL.appendingPathComponent("metadata.json")
                let quarantinedAt: Date
                let hasMetadata: Bool
                if let data = try? Data(contentsOf: metadataURL) {
                    if let decoded = try? decoder.decode(QuarantinedRecordMetadataTimestamp.self, from: data) {
                        quarantinedAt = decoded.quarantinedAt
                        hasMetadata = true
                    } else if let raw = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["quarantinedAt"] as? String,
                              let parsed = fractionalFormatter.date(from: raw) {
                        quarantinedAt = parsed
                        hasMetadata = true
                    } else {
                        quarantinedAt = recordValues?.contentModificationDate
                            ?? recordValues?.creationDate
                            ?? now
                        hasMetadata = false
                    }
                } else {
                    quarantinedAt = recordValues?.contentModificationDate
                        ?? recordValues?.creationDate
                        ?? now
                    hasMetadata = false
                }

                let recordID = "\(sourceID)/\(recordName)"
                records.append(AudioCacheQuarantineRetentionPolicy.Record(
                    id: recordID,
                    sourceID: sourceID,
                    quarantinedAt: quarantinedAt,
                    hasMetadata: hasMetadata
                ))
                recordURLByID[recordID] = recordURL
            }
        }

        let expiredIDs = AudioCacheQuarantineRetentionPolicy.expiredRecordIDs(
            from: records,
            now: now
        )
        var evictedRecords = 0
        for recordID in expiredIDs.sorted() {
            guard let recordURL = recordURLByID[recordID] else { continue }
            let stagedURL = root.appendingPathComponent(
                "\(SourceFileCacheLayout.stagedDeletionPrefix)quarantine-\(UUID().uuidString)",
                isDirectory: true
            )
            do {
                try fileManager.moveItem(at: recordURL, to: stagedURL)
                stagedToDelete.append(stagedURL)
                evictedRecords += 1
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                continue
            } catch {
                plog("⚠️ Quarantined audio cache detach deferred: \(error.localizedDescription)")
            }
        }

        for directory in sourceDirectories {
            _ = directory.path.withCString { rmdir($0) }
        }

        if !stagedToDelete.isEmpty {
            await Self.deleteStagedCacheDirectories(stagedToDelete)
            plog("🧹 Pruned quarantined audio cache evicted=\(evictedRecords) resumed=\(resumedStagedCount)")
        }

        _ = root.path.withCString { rmdir($0) }
        return (evictedRecords, resumedStagedCount)
    }

    /// 统计隔离区当前活跃记录占用的空间，排除已移入待删队列的 `.primuse-deleting-*`。
    nonisolated static func quarantinedAudioCacheSize(under root: URL) -> Int64 {
        let fileManager = FileManager.default
        guard let topEntries = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for entry in topEntries {
            let name = entry.lastPathComponent
            if SourceFileCacheLayout.isStagedDeletion(entryName: name) { continue }
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey])
            if values?.isRegularFile == true {
                total += Int64(values?.totalFileAllocatedSize ?? 0)
                continue
            }
            guard values?.isDirectory == true, values?.isSymbolicLink != true,
                  let childEntries = try? fileManager.contentsOfDirectory(
                      at: entry,
                      includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey]
                  ) else { continue }
            for child in childEntries {
                if SourceFileCacheLayout.isStagedDeletion(entryName: child.lastPathComponent) { continue }
                let childValues = try? child.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey])
                if childValues?.isRegularFile == true {
                    total += Int64(childValues?.totalFileAllocatedSize ?? 0)
                } else {
                    total += Self.allocatedFileBytes(under: child)
                }
            }
        }
        return total
    }

    /// 清除隔离区内全部活跃记录，跳过正在后台回收的 `.primuse-deleting-*` 避免并发冲突。
    nonisolated static func clearActiveQuarantinedAudioCache(
        at root: URL
    ) -> (freedBytes: Int64, failedCount: Int, hasStagedDeletions: Bool) {
        let fileManager = FileManager.default
        guard let topEntries = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey]
        ) else {
            return (0, 0, false)
        }
        var freedBytes: Int64 = 0
        var failedCount = 0
        var hasStagedDeletions = false

        for entry in topEntries {
            let name = entry.lastPathComponent
            if SourceFileCacheLayout.isStagedDeletion(entryName: name) {
                hasStagedDeletions = true
                continue
            }
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey])
            if values?.isRegularFile == true || values?.isSymbolicLink == true {
                do {
                    try fileManager.removeItem(at: entry)
                    freedBytes += Int64(values?.totalFileAllocatedSize ?? 0)
                } catch {
                    failedCount += 1
                }
                continue
            }
            guard values?.isDirectory == true,
                  let childEntries = try? fileManager.contentsOfDirectory(
                      at: entry,
                      includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey]
                  ) else { continue }
            for child in childEntries {
                if SourceFileCacheLayout.isStagedDeletion(entryName: child.lastPathComponent) {
                    hasStagedDeletions = true
                    continue
                }
                let childValues = try? child.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey])
                if childValues?.isRegularFile == true {
                    do {
                        try fileManager.removeItem(at: child)
                        freedBytes += Int64(childValues?.totalFileAllocatedSize ?? 0)
                    } catch {
                        failedCount += 1
                    }
                } else {
                    let removed = Self.removeFiles(under: child, protectedPaths: [])
                    freedBytes += removed.freedBytes
                    failedCount += removed.failedCount
                    if removed.failedCount == 0 {
                        try? fileManager.removeItem(at: child)
                    }
                }
            }
            _ = entry.path.withCString { rmdir($0) }
        }
        _ = root.path.withCString { rmdir($0) }
        return (freedBytes, failedCount, hasStagedDeletions)
    }

    /// 音乐源换了账号或音乐目录后，原来那份音频缓存整体搬进隔离区留着
    /// (`AudioCacheManager.quarantineSourceCacheDirectoryIfReady`)，之后不再读取。
    func quarantinedAudioCacheSize() async -> Int64 {
        let root = AudioCacheManager.quarantineDirectoryURL
        return await Task.detached(priority: .utility) {
            Self.quarantinedAudioCacheSize(under: root)
        }.value
    }

    @discardableResult
    func clearQuarantinedAudioCache() async -> (freedBytes: Int64, failedCount: Int) {
        let root = AudioCacheManager.quarantineDirectoryURL
        let result = await Task.detached(priority: .utility) {
            Self.clearActiveQuarantinedAudioCache(at: root)
        }.value
        if result.hasStagedDeletions {
            scheduleQuarantinedAudioCachePrune(priority: .utility)
        }
        plog("🧹 clearQuarantinedAudioCache: freed \(result.freedBytes / 1024 / 1024)MB, failed=\(result.failedCount)")
        return (result.freedBytes, result.failedCount)
    }

    nonisolated static func removeLegacyWebDAVCaches(for songs: [Song], root: URL) async {
        let fm = FileManager.default
        var pacer = CacheCleanupPacer()
        do {
            let entries = (try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            )) ?? []
            var remaining = Set<String>()
            for entry in entries {
                try await pacer.checkpoint()
                if (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    remaining.insert(entry.lastPathComponent)
                }
            }
            for song in songs {
                guard !remaining.isEmpty else { return }
                try await pacer.checkpoint()
                autoreleasepool {
                    let name = CacheFileNamePolicy.legacySanitized(path: song.filePath)
                    let matches = AudioCachePathFamily.relativePaths(for: name).intersection(remaining)
                    guard !matches.isEmpty else { return }
                    let target = cacheFileURL(root, [name])
                    CloudPlaybackSource.detachSessionFromCache(partialPath: target.path + ".partial")
                    for match in matches {
                        try? fm.removeItem(at: cacheFileURL(root, [match]))
                        remaining.remove(match)
                    }
                }
            }
        } catch is CancellationError { return }
        catch { plog("Source cache cleanup deferred: \(error.localizedDescription)") }
    }

    nonisolated static func deleteConnectorTempCaches(for song: Song) {
        let cacheName = CacheFileNamePolicy.make(path: song.filePath)
        let legacyName = CacheFileNamePolicy.legacySanitized(path: song.filePath)
        let temp = FileManager.default.temporaryDirectory
        let namespace = MusicSourceSecurityRevision.cacheNamespace(for: song.sourceID)
        func scoped(_ root: String) -> URL {
            temp.appendingPathComponent(root)
                .appendingPathComponent(song.sourceID)
                .appendingPathComponent(namespace)
        }
        let candidates = [
            scoped("primuse_smb_cache").appendingPathComponent(cacheName),
            scoped("primuse_smb_cache").appendingPathComponent(legacyName),
            scoped("primuse_ftp_cache").appendingPathComponent(legacyName),
            scoped("primuse_sftp_cache").appendingPathComponent(cacheName),
            scoped("primuse_sftp_cache").appendingPathComponent(legacyName),
            scoped("primuse_webdav_cache").appendingPathComponent(cacheName),
            temp.appendingPathComponent("primuse_webdav_cache").appendingPathComponent(legacyName),
            FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
                .appendingPathComponent("primuse_s3_cache")
                .appendingPathComponent(song.sourceID)
                .appendingPathComponent(namespace)
                .appendingPathComponent(cacheName),
        ]
        for url in candidates where FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) {
            Self.removeCacheFileFamily(at: url)
        }
    }
}
