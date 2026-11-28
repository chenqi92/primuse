import CloudKit
import CryptoKit
import Foundation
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
    var formatVersion = 1
    var key: LibrarySnapshotSync.KeptUploadKey
    var byteCount: Int
    var eligibleLyricsFileNames: [String]?
    var eligibleSongCount: Int
    var artworkBytes: Int
    var hasCloudEligibleSources: Bool
    var preparedAt: Date
    /// 被打断过一次,欠着一次马上重传。
    var retryIsOwed = false
    /// 服务器答过失败(或者连着两次被打断):这个时刻之前不再传。
    var retryNotBefore: Date?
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
        let cloudSourcesDigest: String?
        let radioStations: FileIdentity?
        let lyricsDirectory: FileIdentity?
        let customArtworkDirectory: FileIdentity?
        let songArtworkDirectory: FileIdentity?
        let albumArtworkDirectory: FileIdentity?
        let artistArtworkDirectory: FileIdentity?
    }

    /// 留着的那份对应的曲库样子:上传指纹之外再加歌曲库文件(主文件与日志)的身份 —— 歌曲模型不在内存里时按行写进
    /// 歌曲库的改动不重写 `library-cache.json`,只看指纹会把它们当成「没变」。多算的变化(检查点)只会多导出一次,
    /// 不会把旧的那份当成现在的传上去。
    struct KeptUploadKey: Codable, Equatable, Sendable {
        let fingerprint: AutomaticUploadFingerprint
        let songStore: FileIdentity?
        let songStoreLog: FileIdentity?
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
    #endif

    var automaticUploadDefaults: UserDefaults {
        #if DEBUG
        if let defaults = Self.automaticUploadDefaultsForTesting { return defaults }
        #endif
        return .standard
    }

    var uploadDatabase: (any LibrarySnapshotUploadDatabase)? {
        #if DEBUG
        if let fake = Self.uploadDatabaseForTesting { return fake }
        #endif
        return database
    }

    func automaticUploadFingerprint() -> AutomaticUploadFingerprint? {
        guard let library = Self.fileIdentity(at: libraryCacheURL) else { return nil }
        let cloudSourcesDigest = localSourcesData(including: [])
            .flatMap { cloudOutgoingSourcesData($0) }
            .flatMap { Self.sanitizedSourcesData($0, includeDeviceLocalSources: false) }
            .map(Self.sha256Hex)
        return AutomaticUploadFingerprint(
            formatVersion: 3,
            library: library,
            cloudSourcesDigest: cloudSourcesDigest,
            radioStations: Self.fileIdentity(at: radioStationsURL),
            lyricsDirectory: Self.fileIdentity(
                at: MetadataAssetStore.shared.lyricsDirectoryURL
            ),
            customArtworkDirectory: Self.fileIdentity(
                at: MetadataAssetStore.shared.customArtworkDirectoryURL
            ),
            songArtworkDirectory: Self.fileIdentity(
                at: MetadataAssetStore.shared.artworkDirectoryURL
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

    /// 服务器确认收下了这一份(自动或显式):记下传过的样子,留着的那份与欠着的重试都清掉。
    func recordConfirmedUpload(_ upload: PreparedLibraryUpload) {
        recordCompletedAutomaticUpload(fingerprint: upload.fingerprint)
        automaticUploadDefaults.removeObject(forKey: Self.automaticUploadExportRetryOwedKey)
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

    /// 导出、整理;自动上传选了留着的那份时直接用它。整理好的(自动上传)留在盘上,被打断或传失败时下一次不用再导。
    /// 「答不了」从来不是「空」:导出答不了、整理失败都不交出东西,留着的只会是一份整理成功的完整快照。
    func preparedLibraryUpload(owner: SnapshotUploadOwner) async -> Result<PreparedLibraryUpload, AppleTVTransferFailure> {
        let fingerprint = automaticUploadFingerprint()
        let key = fingerprint.map { keptUploadKey(for: $0) }
        let automatic = owner == .automatic && automaticAttempt.withLock { $0.trigger != nil }
        if automatic, automaticAttempt.withLock({ $0.usesKeptPayload }) {
            if let key, let kept = keptPayload(matching: key) {
                noteAutomaticUploadStage(.transfer, payload: kept.snapshot)
                return .success(kept)
            }
            // 留着的那份读不回来(被清掉了、大小不对、曲库刚变):这一次就地重新导出。
            noteAutomaticUpload("the kept snapshot cannot be used; exporting again", event: "kept payload unusable")
            removeKeptPayload()
            automaticAttempt.withLock { $0.usesKeptPayload = false }
            automaticUploadDefaults.set(Date(), forKey: Self.automaticUploadLastAttemptKey)
        }
        noteAutomaticUploadStage(.export)
        let rawLibraryData: Data
        switch await libraryDataForTransfer() {
        case .success(let data):
            rawLibraryData = data
        case .failure(let failure):
            return .failure(failure)
        }
        // 导出在它自己的任务里跑完,不看取消;这一次已经被取消了就停在这里,不再整理。
        guard !Task.isCancelled else { return .failure(.cancelled) }
        noteAutomaticUploadStage(.preparation)
        guard let cloudSources = cloudSnapshotSources(),
              let preparedSnapshot = await MusicLibrary
                  .preparePortableSnapshotDataIncludingArtworkAssets(
                      rawLibraryData,
                      cloudSources: cloudSources,
                      excludedSourceIDs: Self.deviceSettings(in: directory).optedOutSourceIDs
                  ) else {
            guard !Task.isCancelled else { return .failure(.cancelled) }
            plog("LibrarySnapshotSync: cloud snapshot source filtering failed")
            return .failure(.snapshotPreparationFailed)
        }
        // 整理好了先留下,再看取消:这一次就停在这里,下一次直接传留着的那份。
        let keptFileURL = automatic ? keepPreparedPayload(preparedSnapshot, key: key) : nil
        guard !Task.isCancelled else { return .failure(.cancelled) }
        noteAutomaticUploadStage(.transfer, payload: preparedSnapshot)
        return .success(PreparedLibraryUpload(snapshot: preparedSnapshot, fingerprint: fingerprint, keptFileURL: keptFileURL))
    }

    /// 被打断而不是失败:取消了,或者系统取消了还没做完的 CloudKit 操作(挂起之后常见)。
    static func isCancellation(_ error: Error?) -> Bool {
        if Task.isCancelled || error is CancellationError { return true }
        return (error as? CKError)?.code == .operationCancelled
    }

    // MARK: Kept payload on disk

    var keptUploadDirectory: URL { directory.appendingPathComponent("pending-library-upload", isDirectory: true) }
    private var keptPayloadURL: URL { keptUploadDirectory.appendingPathComponent("payload.json") }
    private var keptManifestURL: URL { keptUploadDirectory.appendingPathComponent("manifest.json") }

    func keptUploadKey(for fingerprint: AutomaticUploadFingerprint) -> KeptUploadKey {
        let store = directory.appendingPathComponent("library-songs.sqlite")
        return KeptUploadKey(
            fingerprint: fingerprint,
            songStore: Self.fileIdentity(at: store),
            songStoreLog: Self.fileIdentity(at: URL(fileURLWithPath: store.path + "-wal"))
        )
    }

    func keptUploadManifest() -> KeptLibraryUploadManifest? {
        guard let data = try? Data(contentsOf: keptManifestURL),
              let manifest = try? JSONDecoder().decode(KeptLibraryUploadManifest.self, from: data),
              manifest.formatVersion == 1 else { return nil }
        return manifest
    }

    func updateKeptManifest(_ change: (inout KeptLibraryUploadManifest) -> Void) {
        guard var manifest = keptUploadManifest() else { return }
        change(&manifest)
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: keptManifestURL, options: .atomic)
    }

    func removeKeptPayload() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: keptUploadDirectory.path) else { return }
        // 清单先删:删到一半时剩下的快照没有清单,不会被当成留着的那份。
        try? fm.removeItem(at: keptManifestURL)
        try? fm.removeItem(at: keptUploadDirectory)
    }

    /// 留着的那份还对应曲库此刻的样子、文件完整时交出它(映射着读,不进 malloc)。
    private func keptPayload(matching key: KeptUploadKey) -> PreparedLibraryUpload? {
        guard let manifest = keptUploadManifest(), manifest.key == key,
              let size = (try? keptPayloadURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              size == manifest.byteCount,
              let data = try? Data(contentsOf: keptPayloadURL, options: .alwaysMapped) else { return nil }
        let snapshot = MusicLibrary.PortableSnapshotTransferData(
            data: data,
            eligibleLyricsFileNames: manifest.eligibleLyricsFileNames.map(Set.init),
            eligibleSongCount: manifest.eligibleSongCount,
            artworkBytes: manifest.artworkBytes,
            hasCloudEligibleSources: manifest.hasCloudEligibleSources
        )
        return PreparedLibraryUpload(snapshot: snapshot, fingerprint: key.fingerprint, keptFileURL: keptPayloadURL)
    }

    /// 把整理好的那份写到盘上留着(它也直接当 CloudKit 附件,不再另写一份暂存)。写不进去时照旧暂存,这一次照传,只是不留。
    private func keepPreparedPayload(_ prepared: MusicLibrary.PortableSnapshotTransferData, key: KeptUploadKey?) -> URL? {
        guard let key else { return nil }
        let fm = FileManager.default
        do {
            removeKeptPayload()
            try fm.createDirectory(at: keptUploadDirectory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var directoryURL = keptUploadDirectory
            try? directoryURL.setResourceValues(values)
            try prepared.data.write(to: keptPayloadURL, options: .atomic)
            let manifest = KeptLibraryUploadManifest(
                key: key,
                byteCount: prepared.data.count,
                eligibleLyricsFileNames: prepared.eligibleLyricsFileNames.map { $0.sorted() },
                eligibleSongCount: prepared.eligibleSongCount,
                artworkBytes: prepared.artworkBytes,
                hasCloudEligibleSources: prepared.hasCloudEligibleSources,
                preparedAt: Date()
            )
            try JSONEncoder().encode(manifest).write(to: keptManifestURL, options: .atomic)
            return keptPayloadURL
        } catch {
            plog("☁️ automatic library upload: the prepared snapshot cannot be kept for a retry — \(error.localizedDescription)")
            removeKeptPayload()
            return nil
        }
    }
}
