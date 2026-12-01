import Foundation
import Observation
import PrimuseKit

// MARK: - Upgrade migration state & launch session

enum CatalogUpgradeMigrationPhase: String, Equatable, Sendable {
    case importingSongs
    case rebuildingGroups
}

enum CatalogUpgradeMigrationState: Equatable, Sendable {
    case idle
    case migrating(imported: Int, total: Int, phase: CatalogUpgradeMigrationPhase)
    case ready
    case failed(String)

    var isMigrating: Bool {
        if case .migrating = self { return true }
        return false
    }

    var showsProgressUI: Bool {
        if case .migrating(_, let total, _) = self { return total >= 20_000 }
        return false
    }
}

enum CatalogUpgradeLaunchSession {
    private static let processSessionID = UUID().uuidString
    #if DEBUG
    nonisolated(unsafe) static var overrideIDForTesting: String?
    #endif

    static var currentID: String {
        #if DEBUG
        if let override = overrideIDForTesting { return override }
        #endif
        return processSessionID
    }
}

@MainActor
@Observable
final class CatalogUpgradeMigrationTracker {
    private(set) var state: CatalogUpgradeMigrationState

    init(initialState: CatalogUpgradeMigrationState = .idle) {
        self.state = initialState
    }
}

extension CatalogUpgradeMigrationTracker {
    func update(_ next: CatalogUpgradeMigrationState) {
        guard state != next else { return }
        state = next
    }
}

// MARK: - Shared mirror types

/// 目录跟着持有方要的输入:分组配置、停用的源、源的显示名。
struct LibraryCatalogMirrorInputs: Equatable, Sendable {
    var grouping: LibraryGroupingConfiguration
    var disabledSourceIDs: Set<String>
    /// nil:调用方还没给(不改目录里已有的名字)。
    var sourceNames: [String: String]?
}

/// 目录的变化,发给读接口(行缓存失效)与主线程上的修订号。
enum LibraryCatalogMirrorEvent: Sendable {
    /// 一次增量写入。`touchedSourceIDs` 只含这次写入的歌所在的源(删除的行不知道源,算全局)。
    case applied(LibraryCatalogChangeSummary, touchedSourceIDs: Set<String>)
    /// 导入、整库分组重建、对账、换配置:整个目录都可能变了。
    case invalidatedAll(reason: String)
    /// 目录能不能读(导入、分组都做完、没有待对账)。
    case readability(Bool)
    /// 不再跟写(停下、出错):目录不会再跟上持有方。
    case stoppedFollowing
}

struct LibraryCatalogMirrorStatistics: Sendable, Equatable {
    var importRuns = 0
    var importsCompleted = 0
    var lastImportStartedAt: Int?
    var resyncs = 0
    var journalCatchUps = 0
    var journalCatchUpRows = 0
    var journalCatchUpFallbacks = 0
    var resyncFallbacksToImport = 0
    var groupingRebuilds = 0
    var frozenReads = 0
    var unreadableSpells = 0
    var appliedOperations = 0
    var skippedOperations = 0
    var overflows = 0
    var failures = 0
    var memoryReleases = 0
}

struct LibraryCatalogMirrorEnvironment: Sendable {
    var catalogURL: URL
    var storeURL: URL
    var startDelay: Duration = .seconds(3)
    var resumeDelay: Duration = .seconds(1)
    var importBatchSize = LibraryScale.importBatchSize
    var applyChunkSize = LibraryScale.importBatchSize
    var maximumQueuedSongs = 50_000
    var verificationTimeout: Duration = .seconds(120)
    var journalCatchUpMaximumRows = 20_000
    var journalCatchUpMaximumRowsPerRevision = 4_096
    var interactionGate: @Sendable () async -> Bool = { true }
    var incrementalApplyGate: @Sendable () async -> Bool = { true }
    var incrementalApplyMaximumPause: Duration = .seconds(1)
    var synchronousGroupingRebuildMaximumSongs = LibraryScale.maxMaterializedRows
    var log: @Sendable (String) -> Void = { _ in }
    var importBatchHook: (@Sendable (LibraryCatalogImportProgress) -> Bool)?
}

/// 线程安全的布尔开关。
final class InteractionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }

    func set(_ newValue: Bool = true) {
        lock.withLock { value = newValue }
    }
}

// MARK: - Legacy source detection & startup classification

enum CatalogUpgradeLegacySource: Sendable {
    case none
    case incrementalStore(url: URL, songCount: Int, contentRevision: Int64, completedMigrationVersion: Int)
    case inlineJSONSnapshot(url: URL, totalSongs: Int, isFallbackFile: Bool)

    var isInlineSnapshot: Bool {
        if case .inlineJSONSnapshot(_, _, let isFallback) = self { return !isFallback }
        return false
    }

    static func hasAnyRecoveryFile(in directory: URL) -> Bool {
        let fm = FileManager.default
        for name in ["library-songs.sqlite", "library-cache.json", "library-cache.backup.json", "library-songs-fallback.json"] {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: directory.appendingPathComponent(name).path, isDirectory: &isDir), !isDir.boolValue {
                return true
            }
        }
        return false
    }

    static func detect(in directory: URL) -> CatalogUpgradeLegacySource {
        let fm = FileManager.default
        let storeURL = directory.appendingPathComponent("library-songs.sqlite")
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: storeURL.path, isDirectory: &isDir), !isDir.boolValue,
           let scanner = try? IncrementalSongStoreScanner(path: storeURL.path),
           let count = try? scanner.songCount(), count > 0 {
            let startup = try? IncrementalSongPageReader.startupState(at: storeURL.path)
            let revision = startup?.contentRevision ?? (try? scanner.contentRevision()) ?? 0
            let migration = startup?.completedMigrationVersion ?? 0
            return .incrementalStore(
                url: storeURL, songCount: count, contentRevision: revision, completedMigrationVersion: migration
            )
        }

        let snapshotURL = directory.appendingPathComponent("library-cache.json")
        let backupURL = directory.appendingPathComponent("library-cache.backup.json")
        let fallbackURL = directory.appendingPathComponent("library-songs-fallback.json")

        for candidate in [snapshotURL, backupURL] {
            guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue,
                  let data = try? Data(contentsOf: candidate, options: .mappedIfSafe) else { continue }
            if !MusicLibrary.snapshotKeepsSongsSeparately(data),
               let count = inlineSongCount(in: data), count > 2_000 {
                return .inlineJSONSnapshot(url: candidate, totalSongs: count, isFallbackFile: false)
            }
            break
        }

        if fm.fileExists(atPath: fallbackURL.path, isDirectory: &isDir), !isDir.boolValue,
           let data = try? Data(contentsOf: fallbackURL, options: .mappedIfSafe),
           let count = inlineSongCount(in: data), count > 0 {
            return .inlineJSONSnapshot(url: fallbackURL, totalSongs: count, isFallbackFile: true)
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

    static func openAndClassify(directory: URL, log: @Sendable (String) -> Void) -> CatalogAuthoritativeBootstrapPlan {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let catalogURL = directory.appendingPathComponent("library-catalog.sqlite")
        let sessionID = CatalogUpgradeLaunchSession.currentID

        let catalog: LibraryCatalog
        do {
            catalog = try LibraryCatalog(path: catalogURL.path)
        } catch {
            guard isSQLiteCorruptionError(error), CatalogUpgradeLegacySource.hasAnyRecoveryFile(in: directory) else {
                log("⛔ catalog open failed: \(error.localizedDescription)")
                return .failed(error.localizedDescription)
            }
            log("⚠️ catalog corrupt on open (\(error.localizedDescription)); removing and rebuilding from legacy store")
            removeCatalogFiles(at: catalogURL)
            do {
                catalog = try LibraryCatalog(path: catalogURL.path)
            } catch {
                log("⛔ catalog recovery open failed: \(error.localizedDescription)")
                return .failed(error.localizedDescription)
            }
        }

        do {
            // Case A: 目录已经是经过校验的唯一歌曲真相。
            if try catalog.isAuthoritative() {
                return .authoritativeReady(catalog: catalog, checkRetiredCleanup: true)
            }

            let legacy = CatalogUpgradeLegacySource.detect(in: directory)
            let completedImport = try catalog.hasCompletedImport
            let existingCatalogSongs = try catalog.songCount(.everything)

            // Case B: 全新空库(无旧库歌曲、无内嵌快照歌曲、目录也是空的)。
            if case .none = legacy, !completedImport, existingCatalogSongs == 0 {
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
                case .none:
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
            case .none:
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

    static func cleanupRetiredLegacyFilesIfNeeded(
        directory: URL,
        catalog: LibraryCatalog,
        sessionID: String,
        log: @Sendable (String) -> Void
    ) {
        guard (try? catalog.shouldCleanRetiredLegacyFiles(currentSessionID: sessionID)) == true else { return }
        let fm = FileManager.default
        let retiredNames = [
            "library-songs.sqlite", "library-songs.sqlite-wal", "library-songs.sqlite-shm",
            "library-startup-cache.plist", "library-derived-index.plist", "library-songs-fallback.json",
        ]
        var removedCount = 0
        for name in retiredNames {
            let fileURL = directory.appendingPathComponent(name)
            if fm.fileExists(atPath: fileURL.path), (try? fm.removeItem(at: fileURL)) != nil { removedCount += 1 }
        }
        do {
            try catalog.markRetiredLegacyFilesCleaned()
            log("🧹 retired legacy song files cleaned count=\(removedCount) session=\(sessionID)")
        } catch {
            log("⚠️ failed to mark retired legacy files cleaned: \(error.localizedDescription)")
        }
    }

    private static func isSQLiteCorruptionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == "GRDB.DatabaseError", nsError.code == 11 || nsError.code == 26 { return true }
        let msg = error.localizedDescription.lowercased()
        return msg.contains("malformed") || msg.contains("not a database") || msg.contains("corrupt")
    }

    private static func removeCatalogFiles(at catalogURL: URL) {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(atPath: catalogURL.path + suffix)
        }
    }
}

// MARK: - Direct authoritative operations & upgrade worker on LibraryCatalogMirror

extension LibraryCatalogMirror {
    struct DirectOperation: Sendable {
        // crash-pattern: allow library-array-property 单次直接写目录的增量行(有界,落地即丢)
        var upserts: [Song]
        var deletingIDs: Set<String>
        var renaming: [String: String]
        var throughSequence: UInt64?
    }

    var isAuthoritativeReady: Bool {
        lock.withLock { state.authoritative && state.readable && !state.poisoned && !state.stopped }
    }

    func configureAuthoritativeReady(
        catalog: LibraryCatalog,
        ownerReady: Bool,
        pendingWrites: LibraryPendingSongWrites
    ) {
        let revision = (try? catalog.songsContentRevision()) ?? 0
        let songCount = (try? catalog.songCount(.everything)) ?? 0
        let rebuildIncomplete = (try? catalog.groupingRebuildInProgress) == true
        lock.withLock {
            state.catalog = catalog
            state.authoritative = true
            state.started = true
            state.ownerReady = ownerReady
            state.readable = !rebuildIncomplete
            state.idle = true
            state.upgradeRunning = false
            state.mirroredRevision = revision
            state.songCount = songCount
            state.releaseCategoriesComplete = songCount == 0 ? true : nil
        }
        if ownerReady, !rebuildIncomplete, songCount > 0, songCount <= LibraryScale.maxMaterializedRows {
            noteReleaseCategoryState(catalog)
        }
        pendingWrites.resumeFollowing()
        announceReadability()
        scheduleAuthoritativeDrain(pendingWrites: pendingWrites)
    }

    func prepareForUpgradeMigration(catalog: LibraryCatalog, ownerReady: Bool, pendingWrites: LibraryPendingSongWrites) {
        pendingWrites.suspend()
        lock.withLock {
            state.catalog = catalog
            state.authoritative = false
            state.started = true
            state.ownerReady = ownerReady
            state.readable = false
            state.idle = false
            state.upgradeRunning = true
        }
    }

    func enqueueAuthoritativeApply(
        upserts: [Song],
        deletingIDs: Set<String>,
        renaming: [String: String],
        throughSequence: UInt64?,
        pendingWrites: LibraryPendingSongWrites
    ) {
        guard !upserts.isEmpty || !deletingIDs.isEmpty || !renaming.isEmpty else {
            if let throughSequence { pendingWrites.acknowledge(throughSequence: throughSequence) }
            return
        }
        let op = DirectOperation(
            upserts: upserts, deletingIDs: deletingIDs, renaming: renaming, throughSequence: throughSequence
        )
        let shouldSchedule = lock.withLock { () -> Bool in
            guard !state.stopped, !state.poisoned, state.authoritative else { return false }
            state.directOperations.append(op)
            state.idle = false
            guard !state.directDrainScheduled else { return false }
            state.directDrainScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        workQueue.async { [self] in
            self.drainAuthoritativeWorkOnWorkQueue(
                pendingWrites: pendingWrites, skipIdleMaintenance: false, fromScheduledAsyncDrain: true
            )
        }
    }

    func scheduleAuthoritativeDrain(pendingWrites: LibraryPendingSongWrites?) {
        var idleWaitersToResume: [CheckedContinuation<Void, Never>] = []
        let shouldSchedule = lock.withLock { () -> Bool in
            guard !state.stopped, !state.poisoned, state.authoritative, !state.directDrainScheduled else { return false }
            let hasConfig = state.inputs != nil && state.inputs != state.appliedInputs
            let hasIndexes = state.ownerReady && (state.folderIndex != nil || !state.fileNameIndexes.isEmpty)
            let hasOps = !state.directOperations.isEmpty
            guard hasConfig || hasIndexes || hasOps || state.ownerReady else {
                if !state.upgradeRunning, !state.applyingDirectOperations {
                    state.idle = true
                    idleWaitersToResume = state.idleWaiters
                    state.idleWaiters = []
                }
                return false
            }
            state.directDrainScheduled = true
            state.idle = false
            return true
        }
        idleWaitersToResume.forEach { $0.resume() }
        guard shouldSchedule else { return }
        workQueue.async { [self] in
            self.drainAuthoritativeWorkOnWorkQueue(
                pendingWrites: pendingWrites, skipIdleMaintenance: false,
                isSyncFlush: false, fromScheduledAsyncDrain: true
            )
        }
    }

    func flushAuthoritativeWritesSync(pendingWrites: LibraryPendingSongWrites) {
        guard hasPendingSyncWork(pendingWrites: pendingWrites) else {
            scheduleAuthoritativeDrain(pendingWrites: pendingWrites)
            return
        }
        let wasFlushing = isFlushingSync.isSet
        do {
            isFlushingSync.set(true)
            defer { isFlushingSync.set(wasFlushing) }
            if DispatchQueue.getSpecific(key: Self.workQueueKey) == true {
                drainAuthoritativeWorkOnWorkQueue(
                    pendingWrites: pendingWrites, skipIdleMaintenance: true,
                    isSyncFlush: true, fromScheduledAsyncDrain: false
                )
            } else {
                workQueue.sync {
                    self.drainAuthoritativeWorkOnWorkQueue(
                        pendingWrites: pendingWrites, skipIdleMaintenance: true,
                        isSyncFlush: true, fromScheduledAsyncDrain: false
                    )
                }
            }
        }
        if !wasFlushing {
            scheduleAuthoritativeDrain(pendingWrites: pendingWrites)
        }
    }

    func waitUntilAuthoritativeWritesCommitted(
        throughSequence: UInt64?,
        pendingWrites: LibraryPendingSongWrites
    ) async -> Bool {
        if let throughSequence {
            let target = max(throughSequence, pendingWrites.lastSequence)
            return await pendingWrites.waitUntilAcknowledged(through: target, timeout: .seconds(120))
        }
        await waitUntilIdle()
        return lock.withLock { !state.poisoned }
    }

    func performReplaceAllAuthoritativeSongsOnWorkQueue(
        _ songs: [Song],
        snapshotImportID: String? = nil,
        pendingWrites: LibraryPendingSongWrites,
        replacedThrough: UInt64,
        writer: (@Sendable (LibraryCatalog, [Song], String?) throws -> Void)? = nil
    ) throws {
        let catalog: LibraryCatalog
        if let existing = lock.withLock({ state.catalog }) {
            catalog = existing
        } else {
            let opened = try LibraryCatalog(path: environment.catalogURL.path)
            lock.withLock { state.catalog = opened }
            catalog = opened
        }
        if let writer {
            try writer(catalog, songs, snapshotImportID)
        } else {
            try Self.defaultReplaceAll(in: catalog, songs: songs, snapshotImportID: snapshotImportID, chunkSize: environment.applyChunkSize)
        }
        let rev = (try? catalog.songsContentRevision()) ?? 0
        lock.withLock {
            state.frozenView = nil
            state.mirroredRevision = rev
            state.songCount = songs.count
            state.authoritative = true
            state.readable = true
        }
        announceReadability()
        events(.invalidatedAll(reason: "replaceAll"))
        pendingWrites.acknowledge(throughSequence: replacedThrough)
    }

    static func defaultReplaceAll(in catalog: LibraryCatalog, songs: [Song], snapshotImportID: String?, chunkSize: Int) throws {
        let existingIDs = try catalog.readingOneVersion { try $0.songIDSet(.everything) }.value
        let stale = existingIDs.subtracting(songs.map(\.id))
        if !stale.isEmpty { _ = try catalog.apply(upserts: [], deletingIDs: stale) }
        let step = max(1, chunkSize)
        for start in stride(from: 0, to: songs.count, by: step) {
            _ = try catalog.apply(upserts: Array(songs[start..<min(songs.count, start + step)]))
        }
        if try catalog.groupingNeedsRebuild { try catalog.rebuildGrouping() }
        try catalog.markAuthoritative(minimumSongsContentRevision: songs.isEmpty ? 0 : 1)
        if let snapshotImportID { try catalog.setMirrorMetadata(["snapshot.lastImportID": snapshotImportID]) }
    }

    func drainAuthoritativeWorkOnWorkQueue(
        pendingWrites: LibraryPendingSongWrites?,
        skipIdleMaintenance: Bool,
        isSyncFlush: Bool = false,
        fromScheduledAsyncDrain: Bool = false
    ) {
        let pendingWrites = pendingWrites ?? defaultPendingWrites
        let syncFlushInvocation = isSyncFlush
        while true {
            guard let catalog = lock.withLock({
                state.authoritative && !state.stopped && !state.poisoned ? state.catalog : nil
            }) else {
                let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    if fromScheduledAsyncDrain { state.directDrainScheduled = false }
                    state.idle = true
                    let w = state.idleWaiters
                    state.idleWaiters = []
                    return w
                }
                waiters.forEach { $0.resume() }
                return
            }
            if !syncFlushInvocation, isFlushingSync.isSet {
                if fromScheduledAsyncDrain { lock.withLock { state.directDrainScheduled = false } }
                return
            }

            let songCount = (try? catalog.songCount(.everything)) ?? 0
            lock.withLock { state.songCount = songCount }
            let allowHeavyRebuild = !syncFlushInvocation || songCount <= environment.synchronousGroupingRebuildMaximumSongs

            do {
                if let configStep = nextAuthoritativeConfigurationStep(allowHeavyRebuild: allowHeavyRebuild) {
                    do {
                        try applyConfiguration(
                            configStep.inputs,
                            folderParents: configStep.parents,
                            fileNameIndexes: configStep.fileNames,
                            allowHeavyRebuild: allowHeavyRebuild,
                            startedDuringSyncFlush: syncFlushInvocation,
                            catalog: catalog
                        )
                    } catch LibraryCatalogError.cancelled {
                        // 整库重建让给了排着队的写入(`shouldCancelGroupingRebuild`)。这一圈接着往下把写入落进目录,
                        // 下一圈再重建。直接跳到下一圈的话写入一直排着、重建一直让路:同步冲洗在调用方(主线程)上
                        // 原地打转,后台这条路则占着工作队列空转,目录再也写不进去。
                        guard lock.withLock({ !state.directOperations.isEmpty }) else { throw LibraryCatalogError.cancelled }
                    }
                }

                let ops = lock.withLock { () -> [DirectOperation] in
                    let taken = state.directOperations
                    state.directOperations = []
                    if !taken.isEmpty { state.applyingDirectOperations = true }
                    return taken
                }
                if !ops.isEmpty {
                    defer { lock.withLock { state.applyingDirectOperations = false } }
                    try applyDirectOperations(ops, catalog: catalog, pendingWrites: pendingWrites)
                    let updatedCount = (try? catalog.songCount(.everything)) ?? songCount
                    lock.withLock { state.songCount = updatedCount }
                }

                var needsDeferredMaintenanceRetry = false
                if !skipIdleMaintenance, !isFlushingSync.isSet,
                   lock.withLock({ state.ownerReady && state.directOperations.isEmpty }) {
                    if lock.withLock({ state.releaseCategoriesComplete == nil }) {
                        noteReleaseCategoryState(catalog)
                    }
                    let hasPendingSorts = (try? catalog.hasPendingSortIndexes()) == true
                    if hasPendingSorts {
                        if interaction.isSet {
                            needsDeferredMaintenanceRetry = true
                        } else if (try? runPendingSortIndexes(catalog: catalog)) != true {
                            needsDeferredMaintenanceRetry = (try? catalog.hasPendingSortIndexes()) == true
                        }
                    }
                    if lock.withLock({ state.directOperations.isEmpty }),
                       (try? catalog.hasPendingReleaseCategoryBackfill()) == true {
                        if interaction.isSet {
                            needsDeferredMaintenanceRetry = true
                        } else if (try? runReleaseCategoryBackfill(catalog: catalog)) != true {
                            needsDeferredMaintenanceRetry = (try? catalog.hasPendingReleaseCategoryBackfill()) == true
                        }
                    }
                }
                if needsDeferredMaintenanceRetry {
                    scheduleDeferredMaintenanceRetry()
                }
            } catch LibraryCatalogError.cancelled {
                // 让路、被新配置取代或同步冲洗让出队列时留在下次循环。
            } catch {
                environment.log("⛔ catalog authoritative write failed: \(error.localizedDescription)")
                lock.withLock { state.statistics.failures += 1 }
                poison()
            }

            if !syncFlushInvocation, isFlushingSync.isSet {
                if fromScheduledAsyncDrain { lock.withLock { state.directDrainScheduled = false } }
                return
            }
            if syncFlushInvocation {
                let moreSyncWork = lock.withLock { () -> Bool in
                    guard !state.stopped, !state.poisoned else { return false }
                    if !state.directOperations.isEmpty { return true }
                    if let inputs = state.inputs {
                        let fast = FastInputs(disabledSourceIDs: inputs.disabledSourceIDs, sourceNames: inputs.sourceNames)
                        if state.appliedFastInputs != fast { return true }
                        if allowHeavyRebuild, state.appliedInputs != inputs { return true }
                    }
                    if allowHeavyRebuild, state.ownerReady,
                       state.folderIndex != nil || !state.fileNameIndexes.isEmpty {
                        return true
                    }
                    return false
                }
                if !moreSyncWork {
                    let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>]? in
                        let hasConfig = state.inputs != nil && state.inputs != state.appliedInputs
                        let hasIndexes = state.ownerReady && (state.folderIndex != nil || !state.fileNameIndexes.isEmpty)
                        guard !hasConfig, !hasIndexes, state.directOperations.isEmpty else { return nil }
                        state.idle = true
                        let w = state.idleWaiters
                        state.idleWaiters = []
                        return w
                    }
                    waiters?.forEach { $0.resume() }
                    return
                }
                continue
            }

            let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>]? in
                let hasConfig = state.inputs != nil && state.inputs != state.appliedInputs
                let hasIndexes = state.ownerReady && (state.folderIndex != nil || !state.fileNameIndexes.isEmpty)
                let needsInitialReleaseCheck = !skipIdleMaintenance && !isFlushingSync.isSet
                    && state.ownerReady && state.releaseCategoriesComplete == nil
                let hasMore = !state.stopped && !state.poisoned
                    && (hasConfig || hasIndexes || !state.directOperations.isEmpty || needsInitialReleaseCheck)
                if hasMore { return nil }
                if fromScheduledAsyncDrain { state.directDrainScheduled = false }
                state.idle = true
                let w = state.idleWaiters
                state.idleWaiters = []
                return w
            }
            if let waiters {
                waiters.forEach { $0.resume() }
                return
            }
        }
    }

    // MARK: - Upgrade migration worker (Case C2 & Case D)

    func startUpgradeMigration(
        catalog: LibraryCatalog,
        legacy: CatalogUpgradeLegacySource,
        isCatchUpOnly: Bool,
        initialInputs: LibraryCatalogMirrorInputs,
        excludingSong: (@Sendable (Song) -> Bool)?,
        pendingWrites: LibraryPendingSongWrites,
        tracker: CatalogUpgradeMigrationTracker,
        onCompleted: @escaping @MainActor @Sendable (_ needsSonglessRewrite: Bool) -> Void
    ) {
        lock.withLock { state.inputs = initialInputs }
        let sessionID = CatalogUpgradeLaunchSession.currentID
        workQueue.async { [self] in
            var succeeded = false
            defer {
                if !succeeded {
                    let waiters = self.lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                        self.state.upgradeRunning = false
                        self.state.idle = true
                        let w = self.state.idleWaiters
                        self.state.idleWaiters = []
                        return w
                    }
                    waiters.forEach { $0.resume() }
                }
            }
            guard !self.isStopped else { return }
            do {
                let inputs = self.lock.withLock { self.state.inputs ?? initialInputs }
                try self.applyConfiguration(inputs, folderParents: nil, fileNameIndexes: [], catalog: catalog)
                let artistNames = inputs.grouping.artistNames

                var minimumContentRevision: Int64 = 0
                var finalTotal = (try? catalog.songCount(.everything)) ?? 0

                if isCatchUpOnly {
                    if case .incrementalStore(let storeURL, let storeCount, let storeRev, _) = legacy {
                        minimumContentRevision = max(storeRev, storeCount > 0 ? 1 : 0)
                        let scanner = try IncrementalSongStoreScanner(path: storeURL.path)
                        self.progress = Progress()
                        self.progress.mirroredRevision = try catalog.mirrorMetadata(MetaKey.storeRevision).flatMap(Int64.init)
                        if self.progress.mirroredRevision != storeRev {
                            if self.progress.mirroredRevision != nil {
                                self.progress.needsCatchUp = true
                                try self.runJournalCatchUp(catalog: catalog, scanner: scanner)
                            } else {
                                self.progress.needsResync = true
                            }
                            if self.progress.needsResync {
                                try self.runResync(catalog: catalog, scanner: scanner)
                            }
                            if self.progress.needsImport {
                                finalTotal = try self.runUpgradeFullStoreImport(
                                    storeURL: storeURL, completedMigration: 10, artistNames: artistNames,
                                    catalog: catalog, tracker: tracker
                                )
                            }
                        } else if (try? catalog.songCount(.everything)) != storeCount {
                            try self.runResync(catalog: catalog, scanner: scanner)
                            if self.progress.needsImport {
                                finalTotal = try self.runUpgradeFullStoreImport(
                                    storeURL: storeURL, completedMigration: 10, artistNames: artistNames,
                                    catalog: catalog, tracker: tracker
                                )
                            }
                        }
                        finalTotal = (try? catalog.songCount(.everything)) ?? storeCount
                    }
                } else {
                    switch legacy {
                    case .incrementalStore(let storeURL, _, let storeRev, let completedMigration):
                        finalTotal = try self.runUpgradeFullStoreImport(
                            storeURL: storeURL, completedMigration: completedMigration, artistNames: artistNames,
                            catalog: catalog, tracker: tracker
                        )
                        if let excludingSong {
                            try self.deleteExcludedAfterStoreImport(catalog: catalog, excludingSong: excludingSong)
                            finalTotal = (try? catalog.songCount(.everything)) ?? finalTotal
                        }
                        minimumContentRevision = max(storeRev, finalTotal > 0 ? 1 : 0)
                    case .inlineJSONSnapshot(let jsonURL, _, _):
                        finalTotal = try self.runUpgradeInlineJSONImport(
                            jsonURL: jsonURL, artistNames: artistNames, excludingSong: excludingSong,
                            catalog: catalog, tracker: tracker
                        )
                        minimumContentRevision = finalTotal > 0 ? 1 : 0
                    case .none:
                        minimumContentRevision = finalTotal > 0 ? 1 : 0
                    }
                }

                guard !self.isStopped else { return }
                if try catalog.groupingNeedsRebuild {
                    let reportedTotal = finalTotal
                    Task { @MainActor in
                        tracker.update(.migrating(imported: reportedTotal, total: reportedTotal, phase: .rebuildingGroups))
                    }
                    try catalog.rebuildGrouping(isCancelled: { [self] in self.isStopped })
                    self.lock.withLock { self.state.statistics.groupingRebuilds += 1 }
                }

                guard !self.isStopped else { return }
                self.noteReleaseCategoryState(catalog)
                try catalog.markAuthoritative(
                    migratedInSession: sessionID,
                    minimumSongsContentRevision: minimumContentRevision
                )
                let rev = (try? catalog.songsContentRevision()) ?? minimumContentRevision
                try? catalog.setMirrorMetadata([MetaKey.storeRevision: String(rev)])

                pendingWrites.resumeFollowing()
                self.lock.withLock {
                    self.state.frozenView = nil
                    self.state.authoritative = true
                    self.state.readable = true
                    self.state.upgradeRunning = false
                    self.state.mirroredRevision = rev
                    self.state.songCount = finalTotal
                }
                self.events(.invalidatedAll(reason: "upgrade"))
                self.announceReadability()
                succeeded = true

                let needsRewrite = legacy.isInlineSnapshot
                let completion = Task { @MainActor in
                    tracker.update(.ready)
                    onCompleted(needsRewrite)
                }
                self.lock.withLock { self.state.upgradeCompletionTask = completion }
                self.drainAuthoritativeWorkOnWorkQueue(pendingWrites: pendingWrites, skipIdleMaintenance: false)
            } catch LibraryCatalogError.cancelled {
                self.environment.log("📚 catalog upgrade paused/cancelled; cursor preserved for next launch")
            } catch {
                self.environment.log("⛔ catalog upgrade migration failed: \(error.localizedDescription)")
                self.lock.withLock { self.state.statistics.failures += 1 }
                self.poison()
                let message = error.localizedDescription
                Task { @MainActor in tracker.update(.failed(message)) }
            }
        }
    }

    private func runUpgradeFullStoreImport(
        storeURL: URL, completedMigration: Int, artistNames: ArtistNameConfiguration,
        catalog: LibraryCatalog, tracker: CatalogUpgradeMigrationTracker
    ) throws -> Int {
        let hook = environment.importBatchHook
        let killed = InteractionFlag()
        let initialCount = (try? catalog.songCount(.everything)) ?? 0
        lock.withLock {
            state.statistics.importRuns += 1
            state.statistics.lastImportStartedAt = initialCount
        }
        let repairClosure: (@Sendable (inout Song) -> Void)? = completedMigration < 10
            ? { @Sendable (song: inout Song) in MusicLibrary.repairLegacySongForUpgrade(&song, configuration: artistNames) } : nil
        let result = try LibraryCatalogImporter.importIncrementalSongStore(
            at: storeURL.path, into: catalog, batchSize: environment.importBatchSize, repairSong: repairClosure,
            progress: { report in
                Task { @MainActor in
                    tracker.update(.migrating(imported: report.imported, total: report.total, phase: .importingSongs))
                }
                if let hook, !hook(report) { killed.set(true) }
            },
            isCancelled: { [self] in killed.isSet || self.isStopped }
        )
        guard !killed.isSet, result.isComplete else { throw LibraryCatalogError.cancelled }
        lock.withLock { state.statistics.importsCompleted += 1 }
        return result.total
    }

    private func runUpgradeInlineJSONImport(
        jsonURL: URL, artistNames: ArtistNameConfiguration, excludingSong: (@Sendable (Song) -> Bool)?,
        catalog: LibraryCatalog, tracker: CatalogUpgradeMigrationTracker
    ) throws -> Int {
        let hook = environment.importBatchHook
        let killed = InteractionFlag()
        lock.withLock { state.statistics.importRuns += 1 }
        let result = try LibraryCatalogImporter.importInlineJSONSongs(
            from: jsonURL, into: catalog, batchSize: environment.importBatchSize, excludingSong: excludingSong,
            repairSong: { song in MusicLibrary.repairLegacySongForUpgrade(&song, configuration: artistNames) },
            progress: { report in
                Task { @MainActor in
                    tracker.update(.migrating(imported: report.imported, total: report.total, phase: .importingSongs))
                }
                if let hook, !hook(report) { killed.set(true) }
            },
            isCancelled: { [self] in killed.isSet || self.isStopped }
        )
        guard !killed.isSet, result.isComplete else { throw LibraryCatalogError.cancelled }
        lock.withLock { state.statistics.importsCompleted += 1 }
        return result.imported
    }

    private func deleteExcludedAfterStoreImport(
        catalog: LibraryCatalog, excludingSong: @Sendable (Song) -> Bool
    ) throws {
        var toDelete: [String] = []
        try catalog.forEachSong(.everything) { _, song in
            if excludingSong(song) { toDelete.append(song.id) }
            return true
        }
        var start = 0
        while start < toDelete.count {
            let end = min(toDelete.count, start + environment.applyChunkSize)
            _ = try catalog.apply(upserts: [], deletingIDs: toDelete[start..<end])
            start = end
        }
    }
}

// MARK: - MusicLibrary upgrade helpers

extension MusicLibrary {
    var upgradeMigrationState: CatalogUpgradeMigrationState {
        catalogHost?.upgradeMigrationState ?? .ready
    }

    nonisolated static func repairLegacySongForUpgrade(_ song: inout Song, configuration: ArtistNameConfiguration) {
        _ = repairLegacyChineseMetadataText(in: &song)
        if song.fileFormat == .dts {
            let ext = (song.filePath as NSString).pathExtension
            if (!song.duration.isFinite || song.duration <= 0), song.isCueTrack, let start = song.cueStartTime {
                if let end = song.cueEndTime, end.isFinite, end > start {
                    song.duration = end - start
                } else if let container = AudioDurationPolicy.provisionalStandaloneDTSDuration(
                    fileSize: song.fileSize, bitRateKbps: song.bitRate, fileExtension: ext
                ), container > start {
                    song.duration = container - start
                    song.cueEndTime = container
                }
            } else if let repaired = AudioDurationPolicy.repairedStoredDTSDuration(
                stored: song.duration, fileSize: song.fileSize, bitRateKbps: song.bitRate,
                fileExtension: ext, format: song.fileFormat
            ) {
                song.duration = repaired
            }
        }
        var probe = song
        fillDerivedIDs(&probe, configuration: configuration)
        if song.artistID == nil { song.artistID = probe.artistID }
        if song.albumID == nil { song.albumID = probe.albumID }
    }
}
