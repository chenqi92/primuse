import Foundation
import PrimuseKit

// MARK: - Legacy source detection & startup classification

enum CatalogUpgradeLegacySource: Sendable {
    case none
    case incrementalStore(url: URL, songCount: Int, contentRevision: Int64, completedMigrationVersion: Int)
    case inlineJSONSnapshot(url: URL, totalSongs: Int, isFallbackFile: Bool)
    /// 旧歌曲文件在,但此刻读不出来(打不开、数不出行数、文件读不进来):里面有没有歌答不了,不能当成没有歌。
    case unreadable(fileName: String, reason: String)

    var isInlineSnapshot: Bool {
        if case .inlineJSONSnapshot(_, _, let isFallback) = self { return !isFallback }
        return false
    }

    /// 探测旧歌曲库 `library-songs.sqlite` 的结果。
    enum StoreProbe: Equatable {
        case songs(count: Int, contentRevision: Int64, completedMigrationVersion: Int)
        /// 文件不在、是空文件、没有歌曲表,或者歌曲表里一行都没有。
        case empty
        case unreadable(String)
    }

    static func probeStore(at storeURL: URL) -> StoreProbe {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: storeURL.path, isDirectory: &isDir), !isDir.boolValue else { return .empty }
        if let size = (try? fm.attributesOfItem(atPath: storeURL.path))?[.size] as? NSNumber, size.int64Value == 0 {
            return .empty
        }
        var reason = "unknown error"
        for attempt in 0..<3 {
            do {
                let scanner = try IncrementalSongStoreScanner(path: storeURL.path)
                let count = try scanner.songCount()
                guard count > 0 else { return .empty }
                let startup = try? IncrementalSongPageReader.startupState(at: storeURL.path)
                let revision = startup?.contentRevision ?? (try? scanner.contentRevision()) ?? 0
                return .songs(
                    count: count, contentRevision: revision,
                    completedMigrationVersion: startup?.completedMigrationVersion ?? 0
                )
            } catch {
                reason = error.localizedDescription
                // 没有歌曲表:这个文件里从来没存过歌。
                if reason.lowercased().contains("no such table") { return .empty }
                if attempt < 2 { Thread.sleep(forTimeInterval: 0.05) }
            }
        }
        return .unreadable(reason)
    }

    static func detect(in directory: URL) -> CatalogUpgradeLegacySource {
        let fm = FileManager.default
        let storeURL = directory.appendingPathComponent("library-songs.sqlite")
        var isDir: ObjCBool = false
        var unreadable: (fileName: String, reason: String)?
        switch probeStore(at: storeURL) {
        case .songs(let count, let revision, let migration):
            return .incrementalStore(
                url: storeURL, songCount: count, contentRevision: revision, completedMigrationVersion: migration
            )
        case .empty:
            break
        case .unreadable(let reason):
            unreadable = (storeURL.lastPathComponent, reason)
        }

        let snapshotURL = directory.appendingPathComponent("library-cache.json")
        let backupURL = directory.appendingPathComponent("library-cache.backup.json")
        let fallbackURL = directory.appendingPathComponent("library-songs-fallback.json")

        // 快照自己带着歌(哪怕不到 2,000 首、走装载那条路导入):读不出来的旧歌曲库只是用不着的残留。
        var snapshotHoldsSongsInline = false
        for candidate in [snapshotURL, backupURL] {
            guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            guard let data = try? Data(contentsOf: candidate, options: .mappedIfSafe) else {
                if unreadable == nil { unreadable = (candidate.lastPathComponent, "file cannot be read") }
                continue
            }
            if !MusicLibrary.snapshotKeepsSongsSeparately(data), let count = inlineSongCount(in: data) {
                snapshotHoldsSongsInline = true
                if count > 2_000 {
                    return .inlineJSONSnapshot(url: candidate, totalSongs: count, isFallbackFile: false)
                }
            }
            break
        }

        if fm.fileExists(atPath: fallbackURL.path, isDirectory: &isDir), !isDir.boolValue,
           let data = try? Data(contentsOf: fallbackURL, options: .mappedIfSafe),
           let count = inlineSongCount(in: data), count > 0 {
            return .inlineJSONSnapshot(url: fallbackURL, totalSongs: count, isFallbackFile: true)
        }
        if let unreadable, !snapshotHoldsSongsInline {
            return .unreadable(fileName: unreadable.fileName, reason: unreadable.reason)
        }
        return .none
    }

    private static func inlineSongCount(in data: Data) -> Int? {
        guard let reader = try? TopLevelJSONArrayReader(data: data, key: "songs") else { return nil }
        var pages = reader.pages(maximumCount: 4_096)
        while (try? pages.next()) != nil {}
        return pages.elementCount
    }
}

enum CatalogAuthoritativeBootstrapPlan {
    case authoritativeReady(catalog: LibraryCatalog, checkRetiredCleanup: Bool)
    case needsCatchUpAndPromote(catalog: LibraryCatalog, legacy: CatalogUpgradeLegacySource, imported: Int, total: Int)
    case needsFullImport(catalog: LibraryCatalog, legacy: CatalogUpgradeLegacySource, imported: Int, total: Int)
    case failed(String)

    #if DEBUG
    /// 测试:退休旧文件的保留期(nil:用 `LibraryCatalog.retiredLegacyFilesRetention`)。
    nonisolated(unsafe) static var retiredLegacyFilesRetentionForTesting: TimeInterval?
    #endif

    static func openAndClassify(directory: URL, log: @Sendable (String) -> Void) -> CatalogAuthoritativeBootstrapPlan {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let catalogURL = directory.appendingPathComponent("library-catalog.sqlite")
        let sessionID = CatalogUpgradeLaunchSession.currentID
        let walBytes = SQLiteDiskReclaim.fileSizes(atPath: catalogURL.path).wal
        let startedAt = ProcessInfo.processInfo.systemUptime

        let catalog: LibraryCatalog
        do {
            catalog = try LibraryCatalog(path: catalogURL.path)
            // 打开前要把上次留下的预写日志读一遍:日志大、开得慢时记一行,启动慢的报告里看得出是不是它。
            let milliseconds = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
            if walBytes > SQLiteDiskReclaim.walLimitBytes || milliseconds > 500 {
                log("catalog opened ms=\(milliseconds) wal=\(walBytes)")
            }
        } catch {
            guard isSQLiteCorruptionError(error) else {
                log("⛔ catalog open failed: \(error.localizedDescription)")
                return .failed(error.localizedDescription)
            }
            // 损坏的目录改名留着,不删:歌可以重新扫描补回来,歌单成员与播放记录不能因为它丢。
            log("⚠️ catalog corrupt on open (\(error.localizedDescription)); keeping it aside and starting a new one")
            guard quarantineCatalogFiles(at: catalogURL) else {
                log("⛔ the corrupt catalog could not be moved aside")
                return .failed(error.localizedDescription)
            }
            do {
                catalog = try LibraryCatalog(path: catalogURL.path)
                try catalog.markRebuiltAfterCorruption()
            } catch {
                log("⛔ catalog recovery open failed: \(error.localizedDescription)")
                return .failed(error.localizedDescription)
            }
        }

        // 系统或语言变了:打开时只拆了本地化排序索引(一个短事务),补建在后台(`📚 catalog localized index back` 那几行)。
        // 与「launch services … library=」的耗时、补齐时的累计毫秒对照。
        if let drop = catalog.localizedIndexDropAtOpen {
            log("📚 catalog localized indexes dropped count=\(drop.droppedCount) ms=\(Int(drop.milliseconds)) "
                + "from=[\(drop.previous)] to=[\(drop.current)] keptOut=[\(drop.keptOut.joined(separator: ","))]; rebuilt in the background")
        }

        do {
            // Case A: 目录已经是经过校验的唯一歌曲真相。
            if try catalog.isAuthoritative() {
                return .authoritativeReady(catalog: catalog, checkRetiredCleanup: true)
            }

            let legacy = CatalogUpgradeLegacySource.detect(in: directory)
            if case .unreadable(let fileName, let reason) = legacy {
                // 旧文件此刻读不出来:不把空目录标成真相,也不动任何文件,下次启动再试。
                log("⛔ legacy song file \(fileName) cannot be read (\(reason)); the catalog is not promoted")
                return .failed("\(fileName): \(reason)")
            }
            let completedImport = try catalog.hasCompletedImport
            let existingCatalogSongs = try catalog.songCount(.everything)

            // Case B: 全新空库(无旧库歌曲、无内嵌快照歌曲、目录也是空的)。
            if case .none = legacy, !completedImport, existingCatalogSongs == 0 {
                // 小状态说歌另外存着,可旧歌曲库没有、目录又是空的:目录文件不见了。歌要靠重新扫描补回来,
                // 与损坏后从空重建一样记下,歌单成员与播放记录这期间不照空目录清。
                if songsWereKeptOutsideTheSnapshot(in: directory) { try catalog.markRebuiltAfterCorruption() }
                try catalog.markAuthoritative(migratedInSession: nil, minimumSongsContentRevision: 0)
                return .authoritativeReady(catalog: catalog, checkRetiredCleanup: false)
            }

            // Case C: Phase A 设备升级(已完成过导入,核对是否追平旧库)。
            if completedImport {
                switch legacy {
                case .incrementalStore(_, let storeCount, let storeRevision, _):
                    let mirrored = try catalog.mirrorMetadata(LibraryCatalogMirror.MetaKey.storeRevision).flatMap(Int64.init)
                    let needsRebuild = try catalog.groupingNeedsRebuild
                    if mirrored == storeRevision, existingCatalogSongs == storeCount, !needsRebuild {
                        try catalog.markAuthoritative(
                            migratedInSession: sessionID,
                            minimumSongsContentRevision: max(storeRevision, storeCount > 0 ? 1 : 0)
                        )
                        return .authoritativeReady(catalog: catalog, checkRetiredCleanup: false)
                    }
                    return .needsCatchUpAndPromote(
                        catalog: catalog, legacy: legacy, imported: existingCatalogSongs,
                        total: max(storeCount, existingCatalogSongs)
                    )
                case .none, .unreadable:
                    if !(try catalog.groupingNeedsRebuild) {
                        let mirrored = try catalog.mirrorMetadata(LibraryCatalogMirror.MetaKey.storeRevision)
                            .flatMap(Int64.init) ?? 0
                        try catalog.markAuthoritative(
                            migratedInSession: sessionID,
                            minimumSongsContentRevision: max(mirrored, existingCatalogSongs > 0 ? 1 : 0)
                        )
                        return .authoritativeReady(catalog: catalog, checkRetiredCleanup: false)
                    }
                    return .needsCatchUpAndPromote(
                        catalog: catalog, legacy: .none, imported: existingCatalogSongs, total: existingCatalogSongs
                    )
                case .inlineJSONSnapshot(_, let totalSongs, _):
                    return .needsFullImport(catalog: catalog, legacy: legacy, imported: 0, total: totalSongs)
                }
            }

            // Case D: 首次升级导入(或上次中断后续导)。
            switch legacy {
            case .incrementalStore(_, let storeCount, _, _):
                return .needsFullImport(
                    catalog: catalog, legacy: legacy, imported: min(existingCatalogSongs, storeCount), total: storeCount
                )
            case .inlineJSONSnapshot(_, let totalSongs, _):
                return .needsFullImport(catalog: catalog, legacy: legacy, imported: 0, total: totalSongs)
            case .none, .unreadable:
                try catalog.markAuthoritative(
                    migratedInSession: existingCatalogSongs > 0 ? sessionID : nil,
                    minimumSongsContentRevision: existingCatalogSongs > 0 ? 1 : 0
                )
                return .authoritativeReady(catalog: catalog, checkRetiredCleanup: false)
            }
        } catch {
            log("⛔ catalog bootstrap classification failed: \(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }

    /// 退休的旧歌曲文件:满足 `LibraryCatalog.shouldCleanRetiredLegacyFiles` 的全部条件(含保留期)才清;
    /// 有一个文件没删掉就不记「已清理」,下次启动再来。
    static func cleanupRetiredLegacyFilesIfNeeded(
        directory: URL,
        catalog: LibraryCatalog,
        sessionID: String,
        now: Date = Date(),
        log: @Sendable (String) -> Void
    ) {
        var retention = LibraryCatalog.retiredLegacyFilesRetention
        #if DEBUG
        if let override = retiredLegacyFilesRetentionForTesting { retention = override }
        #endif
        if (try? catalog.stampMigrationTimeIfMissing(now)) == true {
            log("🧹 retired legacy song files: retention period starts now")
        }
        guard (try? catalog.shouldCleanRetiredLegacyFiles(
            currentSessionID: sessionID, now: now, retention: retention
        )) == true else { return }
        let fm = FileManager.default
        let retiredNames = [
            "library-songs.sqlite", "library-songs.sqlite-wal", "library-songs.sqlite-shm",
            "library-startup-cache.plist", "library-derived-index.plist", "library-songs-fallback.json",
        ]
        var removedCount = 0
        var failedNames: [String] = []
        for name in retiredNames {
            let fileURL = directory.appendingPathComponent(name)
            guard fm.fileExists(atPath: fileURL.path) else { continue }
            do {
                try fm.removeItem(at: fileURL)
                removedCount += 1
            } catch {
                failedNames.append(name)
            }
        }
        guard failedNames.isEmpty else {
            log("⚠️ retired legacy song files not fully removed (\(failedNames.joined(separator: ", "))); will retry next launch")
            return
        }
        do {
            try catalog.markRetiredLegacyFilesCleaned()
            log("🧹 retired legacy song files cleaned count=\(removedCount) session=\(sessionID)")
        } catch {
            log("⚠️ failed to mark retired legacy files cleaned: \(error.localizedDescription)")
        }
    }

    /// 小状态快照在、写明歌不在它里面,而旧歌曲库文件已经不在(退休清掉了):歌本来在目录里。
    private static func songsWereKeptOutsideTheSnapshot(in directory: URL) -> Bool {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: directory.appendingPathComponent("library-songs.sqlite").path),
              let data = try? Data(contentsOf: directory.appendingPathComponent("library-cache.json"), options: .mappedIfSafe)
        else { return false }
        return MusicLibrary.snapshotKeepsSongsSeparately(data)
    }

    private static func isSQLiteCorruptionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == "GRDB.DatabaseError", nsError.code == 11 || nsError.code == 26 { return true }
        let msg = error.localizedDescription.lowercased()
        return msg.contains("malformed") || msg.contains("not a database") || msg.contains("corrupt")
    }

    static let quarantinedCatalogPrefix = "library-catalog.corrupt-"

    /// 把损坏的目录文件改名留在原目录(`library-catalog.corrupt-<Unix 秒>.sqlite` 及其 -wal/-shm),只留最近这一份
    /// (一份可能有几百 MB)。主文件挪不走时返回 false,调用方不新建目录。
    static func quarantineCatalogFiles(at catalogURL: URL, now: Date = Date()) -> Bool {
        let fm = FileManager.default
        let directory = catalogURL.deletingLastPathComponent()
        if let names = try? fm.contentsOfDirectory(atPath: directory.path) {
            for name in names where name.hasPrefix(quarantinedCatalogPrefix) {
                try? fm.removeItem(at: directory.appendingPathComponent(name))
            }
        }
        let keptName = "\(quarantinedCatalogPrefix)\(Int64(now.timeIntervalSince1970)).sqlite"
        for suffix in ["", "-wal", "-shm"] {
            let from = catalogURL.path + suffix
            guard fm.fileExists(atPath: from) else { continue }
            do {
                try fm.moveItem(atPath: from, toPath: directory.appendingPathComponent(keptName + suffix).path)
            } catch {
                // 主文件挪不走:原样留着。日志文件挪不走又留在原处会被套到新目录上,只能去掉。
                if suffix.isEmpty { return false }
                guard (try? fm.removeItem(atPath: from)) != nil else { return false }
            }
        }
        return true
    }
}
