import CloudKit
import CryptoKit
import Foundation
import os
import PrimuseKit

// MARK: - CloudKit seam

/// 整库上传用到的三样 CloudKit 操作(DL6)。App 里就是私有库(`CKDatabase`);测试换成假的,看每一种结束之后盘上记了什么。
protocol LibrarySnapshotUploadDatabase: AnyObject {
    func fetchUploadRecord(_ recordID: CKRecord.ID) async throws -> CKRecord
    /// 存一条记录,返回这条记录自己的结果(nil:服务器没给)。
    func saveUploadRecord(
        _ record: CKRecord, savePolicy: CKModifyRecordsOperation.RecordSavePolicy
    ) async throws -> Result<CKRecord, Error>?
    func deleteUploadRecord(_ recordID: CKRecord.ID) async throws
}

extension CKDatabase: LibrarySnapshotUploadDatabase {
    func fetchUploadRecord(_ recordID: CKRecord.ID) async throws -> CKRecord {
        try await record(for: recordID)
    }

    func saveUploadRecord(
        _ record: CKRecord, savePolicy: CKModifyRecordsOperation.RecordSavePolicy
    ) async throws -> Result<CKRecord, Error>? {
        let (saveResults, _) = try await modifyRecords(saving: [record], deleting: [], savePolicy: savePolicy)
        return saveResults[record.recordID]
    }

    func deleteUploadRecord(_ recordID: CKRecord.ID) async throws {
        _ = try await deleteRecord(withID: recordID)
    }
}

// MARK: - What one upload sends

/// 一次上传要传的那份:整理好的快照、它对应的曲库样子(服务器确认之后记成「传过的样子」)、留在盘上的文件
/// (有的话直接当附件,不再另写一份暂存)。
struct PreparedLibraryUpload: Sendable {
    let snapshot: MusicLibrary.PortableSnapshotTransferData
    let fingerprint: LibrarySnapshotSync.AutomaticUploadFingerprint?
    let keptFileURL: URL?
}

/// 自动上传整理好、还没传成功的那份(盘上,`pending-library-upload/`)。清单最后写:有清单就说明快照写完整了。
struct KeptLibraryUploadManifest: Codable, Equatable, Sendable {
    var formatVersion = 2
    var key: LibrarySnapshotSync.KeptUploadKey
    var byteCount: Int
    var eligibleLyricsFileNames: [String]?
    var eligibleSongCount: Int
    var artworkBytes: Int
    var hasCloudEligibleSources: Bool
    var preparedAt: Date
    /// 快照此刻精确对应的曲库样子(含小状态,不含电台)。
    var stageKey: String?
    /// 除小状态与电台以外的曲库样子(DL8):小状态变了时看它与 `preparationSummary`,把新鲜的小状态头接回 `payload.json`。
    var baseStageKey: String?
    var preparationSummary: PortableSnapshotPreparationRun.FinishSummary?
    /// 整理一共用了多少毫秒(各次加起来;小曲库一口气整理的为 nil)。
    var preparationMilliseconds: Int?
}

extension LibrarySnapshotSync {
    struct FileIdentity: Codable, Equatable, Sendable {
        let size: Int64
        let modificationNanoseconds: Int64
        let fileNumber: UInt64?
        let auxiliaryIdentity: String?
    }

    struct AutomaticUploadFingerprint: Codable, Equatable, Sendable {
        let formatVersion: Int
        let library: FileIdentity
        /// 增量歌曲库的权威内容修订号(`songs-content-revision`,每次写事务内自增,DL8):
        /// 歌曲模型不在内存里时按行写进歌曲库的改动不重写 `library-cache.json`,看它就知道有改动欠着传;
        /// SQLite WAL 合并、重启进程不动它;旧版没有修订号的库为 nil(旧段作废一次)。
        let songStoreRevision: Int64?
        let cloudSourcesDigest: String?
        let radioStations: FileIdentity?
        let lyricsDirectory: FileIdentity?
        let customArtworkDirectory: FileIdentity?
        let songArtworkDirectory: FileIdentity?
        let albumArtworkDirectory: FileIdentity?
        let artistArtworkDirectory: FileIdentity?

        /// 登记传完的那份时,歌词与封面目录按整理第一遍 / 第二遍实际读到的版本记（中途新落下的缓存文件留给下一轮）。
        func withCapturedCaches(from summary: PortableSnapshotPreparationRun.FinishSummary?) -> Self {
            guard let caches = summary?.capturedCacheIdentities else { return self }
            return Self(
                formatVersion: formatVersion,
                library: library,
                songStoreRevision: songStoreRevision,
                cloudSourcesDigest: cloudSourcesDigest,
                radioStations: radioStations,
                lyricsDirectory: caches.lyricsDirectory,
                customArtworkDirectory: customArtworkDirectory,
                songArtworkDirectory: caches.songArtworkDirectory,
                albumArtworkDirectory: caches.albumArtworkDirectory,
                artistArtworkDirectory: caches.artistArtworkDirectory
            )
        }
    }

    /// 留着的快照对应的曲库样子(DL8 起用歌曲库修订号代替主文件与 WAL 文件身份,重启和 WAL 合并都不再作废)。
    struct KeptUploadKey: Codable, Equatable, Sendable {
        let fingerprint: AutomaticUploadFingerprint
        let songStoreRevision: Int64?
    }

    /// `library-cache.json`(+ 增量文件)此刻落盘的小状态与随附本机排除歌曲摘要(DL8:`separateSongStore == true` 时文件里没有整库歌,
    /// 读一次只花几毫秒)。
    struct PersistedSmallStateSnapshot {
        let snapshot: MusicLibrary.Snapshot
        let hasRetainedSongs: Bool
        let retainedSongsDigest: String
        let artworkOverridesDigest: String
    }

    static let automaticUploadFingerprintKey =
        "primuse.librarySnapshot.automaticUploadFingerprint.v1"
    /// 上一次导出开始的时刻(键名沿用原来的「上一次尝试」;只传留着的那份不算)。
    static let automaticUploadLastAttemptKey =
        "primuse.librarySnapshot.automaticUploadLastAttempt.v1"
    /// 上一次导出或整理被打断,欠着一次马上重新导出(DL6)。
    static let automaticUploadExportRetryOwedKey =
        "primuse.librarySnapshot.automaticUploadExportRetryOwed.v1"
    static let readingProgressPendingKey = "primuse.librarySnapshot.readingProgressPending.v1"

    #if DEBUG
    /// 测试:自动上传的记账写进这一份,不碰 App 自己的设置。
    nonisolated(unsafe) static var automaticUploadDefaultsForTesting: UserDefaults?
    /// 测试:假的 CloudKit(私有库在模拟器上拿不到)。
    nonisolated(unsafe) static var uploadDatabaseForTesting: (any LibrarySnapshotUploadDatabase)?
    /// 假的那份只给测试自己建的实例用:测试宿主启动时 `shared` 也会补传音乐源,不能混进去。
    var fakeUploadDatabase: (any LibrarySnapshotUploadDatabase)? {
        self === Self.shared ? nil : Self.uploadDatabaseForTesting
    }
    #endif

    var automaticUploadDefaults: UserDefaults {
        #if DEBUG
        if let defaults = Self.automaticUploadDefaultsForTesting { return defaults }
        #endif
        return Self.automaticUploadStore
    }

    /// 自动上传的记账(上一次导出、重试、计时、留着的那份的样子……)单独存一份设置,不写 App 自己的那份(`.standard`)。
    /// `.standard` 每写一次,SwiftUI 里所有 `@AppStorage` 都当成变了:根视图、首页和各区块整页重画一遍。上传在退到后台
    /// 十来秒时开始与结束各写一串(一开始一次、记账五次),每次一遍,40 万首的真机上主线程接连被占 2–3 秒。
    static let automaticUploadDefaultsSuiteName = "primuse.librarySnapshot.automaticUpload"

    /// 以前写在 `.standard` 里的那几个键。
    static let automaticUploadBookkeepingKeys = [
        automaticUploadFingerprintKey, automaticUploadLastAttemptKey, automaticUploadExportRetryOwedKey,
        readingProgressPendingKey, automaticUploadAttemptsWithoutProgressKey, automaticUploadConsecutiveRestartsKey,
        automaticUploadLastRestartAtKey, automaticUploadRetryNotBeforeKey, automaticUploadTimingsKey,
        automaticUploadInfeasibleLoggedKey,
    ]

    /// `UserDefaults` 本身线程安全(SDK 没标 Sendable)。
    nonisolated(unsafe) private static let automaticUploadStore: UserDefaults = {
        let store = UserDefaults(suiteName: automaticUploadDefaultsSuiteName) ?? .standard
        if store !== UserDefaults.standard {
            moveAutomaticUploadBookkeeping(from: .standard, to: store)
        }
        return store
    }()

    /// 单独那份里记着「旧账搬过了」。
    static let automaticUploadBookkeepingMovedKey = "primuse.librarySnapshot.automaticUploadBookkeepingMoved.v1"

    /// 第一次用到单独那份时把旧版本记在 `.standard` 里的账抄过去,只抄一次(之后单独那份里删掉的键不会被旧值补回来)。
    /// 旧键留在 `.standard` 里不再读写:删一个就让界面整页重画一遍,留着只占几十字节。
    static func moveAutomaticUploadBookkeeping(from old: UserDefaults, to new: UserDefaults) {
        guard !new.bool(forKey: automaticUploadBookkeepingMovedKey) else { return }
        for key in automaticUploadBookkeepingKeys {
            guard let value = old.object(forKey: key), new.object(forKey: key) == nil else { continue }
            new.set(value, forKey: key)
        }
        new.set(true, forKey: automaticUploadBookkeepingMovedKey)
    }

    var uploadDatabase: (any LibrarySnapshotUploadDatabase)? {
        #if DEBUG
        if let fake = fakeUploadDatabase { return fake }
        #endif
        return database
    }

    var catalogURL: URL { directory.appendingPathComponent("library-catalog.sqlite") }
    var songStoreURL: URL { directory.appendingPathComponent("library-songs.sqlite") }

    /// 歌曲库此刻的内容修订号:优先取权威 `LibraryCatalog` 的 `songsContentRevision`,
    /// 尚未升级完成时回退到旧 `library-songs.sqlite` 的 `songs-content-revision`。
    func currentSongStoreRevision() -> Int64? {
        if let catalogRevision = LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogURL.path) {
            return catalogRevision
        }
        guard FileManager.default.fileExists(atPath: songStoreURL.path),
              let state = try? IncrementalSongPageReader.startupState(at: songStoreURL.path),
              state.isAuthoritative, state.contentRevision > 0 else { return nil }
        return state.contentRevision
    }

    private static let smallStateSnapshotCache = OSAllocatedUnfairLock(
        initialState: [String: (identity: FileIdentity, snapshot: PersistedSmallStateSnapshot)]()
    )

    func persistedSmallStateSnapshot() -> PersistedSmallStateSnapshot? {
        let cachePath = libraryCacheURL.standardizedFileURL.path
        let currentIdentity = Self.fileIdentity(at: libraryCacheURL)
        if let currentIdentity,
           let cached = Self.smallStateSnapshotCache.withLock({ $0[cachePath] }),
           cached.identity == currentIdentity {
            return cached.snapshot
        }
        guard let raw = try? MusicLibrary.persistedSnapshotData(at: libraryCacheURL),
              MusicLibrary.snapshotKeepsSongsSeparately(raw) else { return nil }
        let decoder = PortableSnapshotPreparationRun.decoder()
        let encoder = PortableSnapshotPreparationRun.encoder()
        guard let decoded = try? decoder.decode(MusicLibrary.Snapshot.self, from: raw) else { return nil }
        let retained = decoded.songs
        let retainedData = (try? encoder.encode(retained)) ?? Data()
        var head = decoded
        head.songs = []
        head.separateSongStore = nil
        let built = PersistedSmallStateSnapshot(
            snapshot: head,
            hasRetainedSongs: !retained.isEmpty,
            retainedSongsDigest: Self.sha256Hex(retainedData),
            artworkOverridesDigest: PortableSnapshotPreparationRun.artworkOverridesDigest(decoded.artworkOverrides, encoder: encoder)
        )
        if let currentIdentity {
            Self.smallStateSnapshotCache.withLock { cache in
                if cache.count >= 8, cache[cachePath] == nil, let evicted = cache.keys.first {
                    cache.removeValue(forKey: evicted)
                }
                cache[cachePath] = (currentIdentity, built)
            }
        }
        return built
    }

    func makeFreshSmallState(
        from smallState: PersistedSmallStateSnapshot, expectedRevision: Int64
    ) -> PortableSnapshotPreparationRun.FreshSmallState {
        let storeURL = songStoreURL
        let cacheURL = libraryCacheURL
        let hasRetained = smallState.hasRetainedSongs
        return PortableSnapshotPreparationRun.FreshSmallState(
            headSnapshot: smallState.snapshot,
            artworkOverridesDigest: smallState.artworkOverridesDigest,
            lookupSongsByID: { ids in
                Self.lookupSongsInCurrentExportUniverse(
                    ids: ids, songStoreURL: storeURL, expectedRevision: expectedRevision,
                    libraryCacheURL: cacheURL, hasRetainedSongs: hasRetained
                )
            }
        )
    }

    static func lookupSongsInCurrentExportUniverse(
        ids: Set<String>, songStoreURL: URL, expectedRevision: Int64,
        libraryCacheURL: URL, hasRetainedSongs: Bool
    ) -> [Song]? {
        guard !ids.isEmpty else { return [] }
        let catalogPath = songStoreURL.deletingLastPathComponent().appendingPathComponent("library-catalog.sqlite").path
        let fromStore: [Song]
        if LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath) == expectedRevision,
           let catalog = try? LibraryCatalog(path: catalogPath) {
            let asked = Array(ids)
            var fetched: [Song] = []
            var start = 0
            while start < asked.count {
                let end = min(asked.count, start + LibraryScale.maxMaterializedRows)
                guard let batch = try? catalog.songs(ids: Array(asked[start..<end])) else { return nil }
                fetched.append(contentsOf: batch.compactMap { $0 })
                start = end
            }
            guard LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath) == expectedRevision else {
                return nil
            }
            fromStore = fetched
        } else {
            guard let state = try? IncrementalSongPageReader.startupState(at: songStoreURL.path),
                  state.isAuthoritative, state.contentRevision == expectedRevision,
                  let legacySongs = try? IncrementalSongPageReader.savedQueueSongs(
                      at: songStoreURL.path, ids: Array(ids), minimumMigration: 0
                  ) else {
                return nil
            }
            fromStore = legacySongs
        }
        guard hasRetainedSongs else { return fromStore }
        guard let raw = try? MusicLibrary.persistedSnapshotData(at: libraryCacheURL),
              MusicLibrary.snapshotKeepsSongsSeparately(raw),
              let decoded = try? PortableSnapshotPreparationRun.decoder().decode(MusicLibrary.Snapshot.self, from: raw) else {
            return nil
        }
        let storeIDs = Set(fromStore.map(\.id))
        return fromStore + decoded.songs.filter { ids.contains($0.id) && !storeIDs.contains($0.id) }
    }

    func automaticUploadFingerprint() -> AutomaticUploadFingerprint? {
        // 目录是从空重新开始的(损坏或者不见了)、歌还没重新扫描补齐:这份曲库不完整,不自动上传去替换云端那一份。
        // 没有指纹就是「不欠上传」;手动上传不走这里。
        guard !LibraryCatalog.startedEmptyAndNotYetRefilled(atCatalogPath: catalogURL.path) else { return nil }
        guard let library = Self.fileIdentity(at: libraryCacheURL) else { return nil }
        let cloudSourcesDigest = localSourcesData(including: [])
            .flatMap { cloudOutgoingSourcesData($0) }
            .flatMap { Self.sanitizedSourcesData($0, includeDeviceLocalSources: false) }
            .map(Self.sha256Hex)
        return AutomaticUploadFingerprint(
            formatVersion: 5,
            library: library,
            songStoreRevision: currentSongStoreRevision(),
            cloudSourcesDigest: cloudSourcesDigest,
            radioStations: Self.fileIdentity(at: radioStationsURL),
            lyricsDirectory: Self.fileIdentity(
                at: MetadataAssetStore.shared.lyricsDirectoryURL
            ),
            customArtworkDirectory: Self.fileIdentity(
                at: MetadataAssetStore.shared.customArtworkDirectoryURL
            ),
            songArtworkDirectory: Self.fileIdentity(
                at: MetadataAssetStore.shared.artworkContentDirectoryURL
            ),
            albumArtworkDirectory: Self.fileIdentity(
                at: MetadataAssetStore.shared.artworkDirectoryURL.appendingPathComponent("album")
            ),
            artistArtworkDirectory: Self.fileIdentity(
                at: MetadataAssetStore.shared.artworkDirectoryURL.appendingPathComponent("artist")
            )
        )
    }

    /// 服务器上一次确认收下的那份对应的样子。
    func lastUploadedFingerprint() -> AutomaticUploadFingerprint? {
        automaticUploadDefaults.data(forKey: Self.automaticUploadFingerprintKey)
            .flatMap { try? PropertyListDecoder().decode(AutomaticUploadFingerprint.self, from: $0) }
    }

    func recordCompletedAutomaticUpload(
        fingerprint: AutomaticUploadFingerprint?
    ) {
        automaticUploadDefaults.removeObject(forKey: Self.readingProgressPendingKey)
        guard let fingerprint,
              let data = try? PropertyListEncoder().encode(fingerprint) else { return }
        automaticUploadDefaults.set(data, forKey: Self.automaticUploadFingerprintKey)
    }

    /// 服务器确认收下了这一份(自动或显式):记下传过的样子,留着的各段与欠着的重试都清掉。
    func recordConfirmedUpload(_ upload: PreparedLibraryUpload) {
        recordCompletedAutomaticUpload(fingerprint: upload.fingerprint)
        let defaults = automaticUploadDefaults
        defaults.removeObject(forKey: Self.automaticUploadExportRetryOwedKey)
        defaults.removeObject(forKey: Self.automaticUploadAttemptsWithoutProgressKey)
        defaults.removeObject(forKey: Self.automaticUploadConsecutiveRestartsKey)
        defaults.removeObject(forKey: Self.automaticUploadLastRestartAtKey)
        defaults.removeObject(forKey: Self.automaticUploadRetryNotBeforeKey)
        defaults.removeObject(forKey: Self.automaticUploadInfeasibleLoggedKey)
        defaults.removeObject(forKey: Self.automaticUploadTooLargeExportKey)
        removeKeptPayload()
    }

    static func fileIdentity(at url: URL) -> FileIdentity? {
        guard let attributes = try? FileManager.default.attributesOfItem(
            atPath: url.path
        ), let size = (attributes[.size] as? NSNumber)?.int64Value,
        let modifiedAt = attributes[.modificationDate] as? Date else {
            return nil
        }
        return FileIdentity(
            size: size,
            modificationNanoseconds: Int64(
                (modifiedAt.timeIntervalSince1970 * 1_000_000_000).rounded()
            ),
            fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
            auxiliaryIdentity: url.lastPathComponent == "library-cache.json"
                ? MusicLibrary.snapshotDeltaIdentity(for: url) : nil
        )
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 导出、整理。自动上传按段做(DL7,`automaticPreparedUpload()`:从留着的一段接着做,做完一段留一段);
    /// 显式上传照旧每次重新导出、整理,不碰留着的。
    /// 「答不了」从来不是「空」:导出答不了、整理失败都不交出东西,留着的只会是完整的一段。
    func preparedLibraryUpload(owner: SnapshotUploadOwner) async -> Result<PreparedLibraryUpload, AppleTVTransferFailure> {
        if owner == .automatic, automaticAttempt.withLock({ $0.trigger != nil }) {
            return await automaticPreparedUpload()
        }
        let fingerprint = automaticUploadFingerprint()
        let rawLibraryData: Data
        switch await libraryDataForTransfer() {
        case .success(let data):
            rawLibraryData = data
        case .failure(let failure):
            return .failure(failure)
        }
        // 导出在它自己的任务里跑完,不看取消;这一次已经被取消了就停在这里,不再整理。
        guard !Task.isCancelled else { return .failure(.cancelled) }
        let excluded = Self.deviceSettings(in: directory).optedOutSourceIDs
        let cloudSources = cloudSnapshotSources()
        guard let cloudSources,
              let preparedSnapshot = await MusicLibrary
                  .preparePortableSnapshotDataIncludingArtworkAssets(
                      rawLibraryData,
                      cloudSources: cloudSources,
                      excludedSourceIDs: excluded
                  ) else {
            guard !Task.isCancelled else { return .failure(.cancelled) }
            logCloudSnapshotSourceFilteringFailure(
                stage: "explicitOrOneShot",
                cloudSources: cloudSources,
                excludedSourceIDs: excluded,
                exportData: rawLibraryData
            )
            return .failure(.snapshotPreparationFailed)
        }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        return .success(PreparedLibraryUpload(snapshot: preparedSnapshot, fingerprint: fingerprint, keptFileURL: nil))
    }

    func logCloudSnapshotSourceFilteringFailure(
        stage: String,
        cloudSources: [MusicSource]?,
        excludedSourceIDs: Set<String>,
        exportData: Data?
    ) {
        var headDecodeDetail: String?
        if cloudSources != nil, let exportData {
            do {
                let reader = try TopLevelJSONArrayReader(data: exportData, key: "songs")
                _ = try PortableSnapshotPreparationRun.decoder()
                    .decode(MusicLibrary.Snapshot.self, from: reader.objectWithEmptyArray())
            } catch {
                headDecodeDetail = SnapshotSourceFilterDiagnosticsPolicy.describeError(error)
            }
        }
        let diagnosis = SnapshotSourceFilterDiagnosticsPolicy.diagnose(
            stage: stage,
            sourcesURL: sourcesURL,
            deletionsURL: directory.appendingPathComponent(MusicSourceDeletionRecord.fileName),
            cloudSources: cloudSources,
            excludedSourceIDs: excludedSourceIDs,
            exportData: exportData,
            preparationFailureDetail: headDecodeDetail
        )
        plog(diagnosis.message)
    }

    /// 被打断而不是失败:取消了,或者系统取消了还没做完的 CloudKit 操作(挂起之后常见)。
    static func isCancellation(_ error: Error?) -> Bool {
        if Task.isCancelled || error is CancellationError { return true }
        return (error as? CKError)?.code == .operationCancelled
    }

    // MARK: Kept payload on disk

    var keptUploadDirectory: URL { directory.appendingPathComponent("pending-library-upload", isDirectory: true) }
    var keptPayloadURL: URL { keptUploadDirectory.appendingPathComponent("payload.json") }
    private var keptManifestURL: URL { keptUploadDirectory.appendingPathComponent("manifest.json") }

    func keptUploadKey(for fingerprint: AutomaticUploadFingerprint) -> KeptUploadKey {
        KeptUploadKey(fingerprint: fingerprint, songStoreRevision: fingerprint.songStoreRevision)
    }

    func keptUploadManifest() -> KeptLibraryUploadManifest? {
        guard let data = try? Data(contentsOf: keptManifestURL),
              let manifest = try? JSONDecoder().decode(KeptLibraryUploadManifest.self, from: data),
              manifest.formatVersion == 2 else { return nil }
        return manifest
    }

    /// 删掉留着的一切(服务器确认之后;显式上传确认了也删 —— 系统那边还在传的旧的那次传不上去:设备记录的 change tag 已经变了)。
    func removeKeptPayload() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: keptUploadDirectory.path) else { return }
        // 清单先删:删到一半时剩下的快照没有清单,不会被当成留着的那份。
        try? fm.removeItem(at: keptManifestURL)
        try? fm.removeItem(at: keptUploadDirectory.appendingPathComponent("export-manifest.json"))
        try? fm.removeItem(at: keptUploadDirectory)
    }

    /// 只删整理好的快照(清单先删);导出、检查点、交给系统的那次不动。
    func removeKeptSnapshotFiles() {
        let fm = FileManager.default
        try? fm.removeItem(at: keptManifestURL)
        try? fm.removeItem(at: keptPayloadURL)
    }

    /// 留着的那份还对应曲库此刻的样子、文件完整时交出它(映射着读,不进 malloc);只有小状态变了时当场换前面的小状态头(DL8)。
    func keptPayload(matching fingerprint: AutomaticUploadFingerprint) -> PreparedLibraryUpload? {
        let smallState = persistedSmallStateSnapshot()
        let exportKey = keptExportKey(for: fingerprint, smallState: smallState)
        let baseKey = baseStageKey(for: fingerprint, exportKey: exportKey)
        let exactKey = exactStageKey(baseStageKey: baseKey, library: fingerprint.library)
        guard let manifest = keptUploadManifest(),
              let size = (try? keptPayloadURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              size == manifest.byteCount else { return nil }
        let data: Data
        if manifest.stageKey == exactKey || (manifest.stageKey == nil && manifest.key == keptUploadKey(for: fingerprint)) {
            guard let mapped = try? Data(contentsOf: keptPayloadURL, options: .alwaysMapped) else { return nil }
            data = mapped
        } else if manifest.baseStageKey == baseKey,
                  let revision = fingerprint.songStoreRevision,
                  let smallState,
                  let summary = manifest.preparationSummary,
                  let cloudSources = cloudSnapshotSources() {
            let excluded = Self.deviceSettings(in: directory).optedOutSourceIDs
            let fresh = makeFreshSmallState(from: smallState, expectedRevision: revision)
            guard let spliced = PortableSnapshotPreparationRun.spliceFreshSmallStateOntoPreparedPayload(
                at: keptPayloadURL, summary: summary, artworkBytes: manifest.artworkBytes, freshSmallState: fresh,
                cloudSources: cloudSources, excludedSourceIDs: excluded,
                maximumArtworkBytes: MusicLibrary.portableArtworkBudgetBytes
            ) else { return nil }
            let refreshedTransfer = MusicLibrary.PortableSnapshotTransferData(
                data: spliced,
                eligibleLyricsFileNames: manifest.eligibleLyricsFileNames.map(Set.init),
                eligibleSongCount: manifest.eligibleSongCount,
                artworkBytes: manifest.artworkBytes,
                hasCloudEligibleSources: manifest.hasCloudEligibleSources
            )
            guard writeKeptSnapshotManifest(
                refreshedTransfer, fingerprint: fingerprint, baseStageKey: baseKey,
                exactStageKey: exactKey, preparationSummary: summary,
                preparationMilliseconds: manifest.preparationMilliseconds
            ) else { return nil }
            noteAutomaticUpload(
                "stage reused: snapshot (small state changed) bytes=\(spliced.count)",
                event: "reused: snapshot"
            )
            data = spliced
        } else {
            return nil
        }
        let snapshot = MusicLibrary.PortableSnapshotTransferData(
            data: data,
            eligibleLyricsFileNames: manifest.eligibleLyricsFileNames.map(Set.init),
            eligibleSongCount: manifest.eligibleSongCount,
            artworkBytes: manifest.artworkBytes,
            hasCloudEligibleSources: manifest.hasCloudEligibleSources
        )
        return PreparedLibraryUpload(
            snapshot: snapshot,
            fingerprint: fingerprint.withCapturedCaches(from: manifest.preparationSummary),
            keptFileURL: keptPayloadURL
        )
    }

    /// 整理好的那份的清单(快照已经在 `payload.json` 里):最后写,有它才算留下了。
    @discardableResult
    func writeKeptSnapshotManifest(
        _ prepared: MusicLibrary.PortableSnapshotTransferData, fingerprint: AutomaticUploadFingerprint,
        baseStageKey: String? = nil, exactStageKey: String? = nil,
        preparationSummary: PortableSnapshotPreparationRun.FinishSummary? = nil,
        preparationMilliseconds: Int?
    ) -> Bool {
        let computedBase = baseStageKey ?? self.baseStageKey(
            for: fingerprint, exportKey: keptExportKey(for: fingerprint, smallState: persistedSmallStateSnapshot())
        )
        let computedExact = exactStageKey ?? self.exactStageKey(baseStageKey: computedBase, library: fingerprint.library)
        let manifest = KeptLibraryUploadManifest(
            key: keptUploadKey(for: fingerprint),
            byteCount: prepared.data.count,
            eligibleLyricsFileNames: prepared.eligibleLyricsFileNames.map { $0.sorted() },
            eligibleSongCount: prepared.eligibleSongCount,
            artworkBytes: prepared.artworkBytes,
            hasCloudEligibleSources: prepared.hasCloudEligibleSources,
            preparedAt: Date(),
            stageKey: computedExact,
            baseStageKey: computedBase,
            preparationSummary: preparationSummary,
            preparationMilliseconds: preparationMilliseconds
        )
        do {
            try JSONEncoder().encode(manifest).write(to: keptManifestURL, options: .atomic)
            return true
        } catch {
            plog("☁️ automatic library upload: the prepared snapshot cannot be kept for a retry — \(error.localizedDescription)")
            removeKeptSnapshotFiles()
            return false
        }
    }

    /// 把整理好的那份写到盘上留着(小曲库一口气整理完的;它也直接当 CloudKit 附件,不再另写一份暂存)。
    /// 写不进去时照旧暂存,这一次照传,只是不留。
    func keepPreparedPayload(
        _ prepared: MusicLibrary.PortableSnapshotTransferData, fingerprint: AutomaticUploadFingerprint?,
        preparationSummary: PortableSnapshotPreparationRun.FinishSummary? = nil
    ) -> URL? {
        guard let fingerprint else { return nil }
        do {
            removeKeptSnapshotFiles()
            try prepareKeptUploadDirectory()
            try prepared.data.write(to: keptPayloadURL, options: .atomic)
        } catch {
            plog("☁️ automatic library upload: the prepared snapshot cannot be kept for a retry — \(error.localizedDescription)")
            removeKeptSnapshotFiles()
            return nil
        }
        return writeKeptSnapshotManifest(
            prepared, fingerprint: fingerprint, preparationSummary: preparationSummary, preparationMilliseconds: nil
        ) ? keptPayloadURL : nil
    }
}
