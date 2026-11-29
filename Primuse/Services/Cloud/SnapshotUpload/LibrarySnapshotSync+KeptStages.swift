import CryptoKit
import Foundation
import PrimuseKit

/// 自动上传在盘上留着的各段(DL7、DL8),都在 `pending-library-upload/` 里(不进备份):
/// - `export.json` + `export-manifest.json`:导出的整库快照(5.5 万首约 49 MB)。DL8 起键 = 歌曲库内容修订号 +
///   随附本机排除歌曲的摘要 —— 听歌、点喜欢、改歌单、写历史、重启进程或 SQLite WAL 合并都不动歌的字节,不为此重导 49 MB。
/// - `preparation/`:整理到一半的检查点(`PortableSnapshotPreparationStore`)。键 = 导出的身份 + 源 + 歌词与封面目录 +
///   整理条件(含自定义封面覆盖摘要):听歌、点喜欢、改歌单只换收尾拼在前面的新鲜小状态头,做过的页不重做。
/// - `payload.json` + `manifest.json`:整理好的快照。小状态没变时直接传;只动了小状态、且封面没撞预算墙也没走退路时当场换头再传。
/// - `transfer/`:交给系统长时操作的那次传输(附件是快照的硬链接)与它的结果。
/// 每存下一段就删掉前一段;歌曲行或源/封面变了(键对不上)的段在下一次决定时删掉。清单(或小头)总是最后写:有它才算存下了。
struct KeptUploadStages {
    var export: KeptExportManifest?
    /// 对得上的导出旁边有检查点(细的核对在接着整理时)。
    var hasPreparationCheckpoint = false
    var snapshot: KeptLibraryUploadManifest?
    /// 交给系统的那次,传的正是留着的这份快照。
    var transfer: AutomaticTransferRecord?
    /// 盘上有、但对不上曲库此刻样子的段。
    var stale: [String] = []

    var newest: AutomaticLibraryUploadPolicy.KeptStage? {
        if let transfer, snapshot != nil {
            return transfer.deviceRecordSavedAt != nil ? .deviceRecordSaved : .transferInSystem
        }
        if snapshot != nil { return .snapshot }
        if export != nil { return hasPreparationCheckpoint ? .preparation : .export }
        return nil
    }
}

/// 留着的导出的清单。
struct KeptExportManifest: Codable, Equatable, Sendable {
    var formatVersion = 2
    var key: LibrarySnapshotSync.KeptExportKey
    /// 导出那一刻 `library-cache.json` 的身份(用来认出之后小状态变过、记一行 `stage reused: export`)。
    var libraryAtExport: LibrarySnapshotSync.FileIdentity?
    var byteCount: Int
    var milliseconds: Int
    var exportedAt: Date
}

extension LibrarySnapshotSync {
    /// 导出的歌数组对应的曲库样子(DL8):有独立歌曲库修订号时只看修订号与随附的本机排除歌曲摘要;没有修订号的旧库退回看文件身份。
    struct KeptExportKey: Codable, Equatable, Sendable {
        let songStoreRevision: Int64?
        let retainedSongsDigest: String?
        let legacyLibrary: FileIdentity?
    }

    /// 不到这么大的导出不留(整理与传在一次后台时间里做得完:1 万首以内,见 P3-design 20z 的量法),免得小曲库多写一份。
    static let keptStageMinimumBytes = 8 << 20

    /// 连着几次没有进展、连着几次丢段重起、留着的一段等到什么时候再接着做、本机量到的各段耗时(DL7–DL8,本机设置)。
    static let automaticUploadAttemptsWithoutProgressKey = "primuse.librarySnapshot.automaticUploadAttemptsWithoutProgress.v1"
    static let automaticUploadConsecutiveRestartsKey = "primuse.librarySnapshot.automaticUploadConsecutiveRestarts.v1"
    static let automaticUploadLastRestartAtKey = "primuse.librarySnapshot.automaticUploadLastRestartAt.v1"
    static let automaticUploadRetryNotBeforeKey = "primuse.librarySnapshot.automaticUploadRetryNotBefore.v1"
    static let automaticUploadTimingsKey = "primuse.librarySnapshot.automaticUploadTimings.v1"
    static let automaticUploadInfeasibleLoggedKey = "primuse.librarySnapshot.automaticUploadInfeasibleLogged.v1"

    #if DEBUG
    /// 测试:自动上传整理时每页多少首(默认 1000)、不到多少字节的导出不留(默认 8 MiB)。
    nonisolated(unsafe) static var automaticPreparationPageSizeForTesting: Int?
    nonisolated(unsafe) static var keptStageMinimumBytesForTesting: Int?
    #endif

    var automaticPreparationPageSize: Int {
        #if DEBUG
        if let size = Self.automaticPreparationPageSizeForTesting { return size }
        #endif
        return 1_000
    }

    var effectiveKeptStageMinimumBytes: Int {
        #if DEBUG
        if let bytes = Self.keptStageMinimumBytesForTesting { return bytes }
        #endif
        return Self.keptStageMinimumBytes
    }

    // MARK: Paths

    var keptExportURL: URL { keptUploadDirectory.appendingPathComponent("export.json") }
    private var keptExportManifestURL: URL { keptUploadDirectory.appendingPathComponent("export-manifest.json") }
    var keptPreparationDirectory: URL { keptUploadDirectory.appendingPathComponent("preparation", isDirectory: true) }
    var keptTransferDirectory: URL { keptUploadDirectory.appendingPathComponent("transfer", isDirectory: true) }

    // MARK: Keys

    func keptExportKey(
        for fingerprint: AutomaticUploadFingerprint, smallState: PersistedSmallStateSnapshot? = nil
    ) -> KeptExportKey {
        if let revision = fingerprint.songStoreRevision,
           let state = smallState ?? persistedSmallStateSnapshot() {
            return KeptExportKey(
                songStoreRevision: revision,
                retainedSongsDigest: state.retainedSongsDigest,
                legacyLibrary: nil
            )
        }
        return KeptExportKey(songStoreRevision: nil, retainedSongsDigest: nil, legacyLibrary: fingerprint.library)
    }

    /// 除小状态(`library-cache.json`)与电台以外的曲库样子:整理检查点的身份用它,听歌与改歌单不会改变它(DL8)。
    func baseStageKey(for fingerprint: AutomaticUploadFingerprint, exportKey: KeptExportKey) -> String {
        struct BaseParts: Encodable {
            let formatVersion: Int
            let export: KeptExportKey
            let cloudSourcesDigest: String?
            let lyricsDirectory: FileIdentity?
            let customArtworkDirectory: FileIdentity?
            let songArtworkDirectory: FileIdentity?
            let albumArtworkDirectory: FileIdentity?
            let artistArtworkDirectory: FileIdentity?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(BaseParts(
            formatVersion: fingerprint.formatVersion,
            export: exportKey,
            cloudSourcesDigest: fingerprint.cloudSourcesDigest,
            lyricsDirectory: fingerprint.lyricsDirectory,
            customArtworkDirectory: fingerprint.customArtworkDirectory,
            songArtworkDirectory: fingerprint.songArtworkDirectory,
            albumArtworkDirectory: fingerprint.albumArtworkDirectory,
            artistArtworkDirectory: fingerprint.artistArtworkDirectory
        ))) ?? Data()
        return Self.sha256Hex(data)
    }

    func exactStageKey(baseStageKey: String, library: FileIdentity) -> String {
        struct ExactParts: Encodable {
            let base: String
            let library: FileIdentity
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(ExactParts(base: baseStageKey, library: library))) ?? Data()
        return Self.sha256Hex(data)
    }

    /// 整理好的快照与系统传输此刻精确对应的样子(含小状态,不含电台)。
    func keptStageKey(for fingerprint: AutomaticUploadFingerprint) -> String {
        let base = baseStageKey(for: fingerprint, exportKey: keptExportKey(for: fingerprint))
        return exactStageKey(baseStageKey: base, library: fingerprint.library)
    }

    /// 留着的快照在只有小状态变了时能不能直接换头复用(只读小状态与清单,不映射大文件)。
    func canSpliceKeptSnapshot(
        _ manifest: KeptLibraryUploadManifest,
        fingerprint: AutomaticUploadFingerprint,
        baseStageKey: String,
        smallState: PersistedSmallStateSnapshot?
    ) -> Bool {
        guard manifest.baseStageKey == baseStageKey,
              fingerprint.songStoreRevision != nil,
              let summary = manifest.preparationSummary,
              !summary.hitArtworkBudgetLimit,
              !summary.usedFallbackRung,
              let smallState,
              smallState.artworkOverridesDigest == summary.artworkOverridesDigest else {
            return false
        }
        var cleanHead = smallState.snapshot
        cleanHead.songs = []
        cleanHead.separateSongStore = nil
        guard let encodedHead = try? PortableSnapshotPreparationRun.encoder().encode(cleanHead) else { return false }
        let limits = MusicLibrary.PortableSnapshotSizeLimits.standard
        let effectiveExportCount = encodedHead.count + max(0, summary.songArrayByteCount - 2)
        let availableEncodedBytes = max(0, limits.encodedBytes - effectiveExportCount - 512)
        let maxRawBytes = min(max(0, MusicLibrary.portableArtworkBudgetBytes), availableEncodedBytes * 3 / 4)
        return manifest.artworkBytes <= maxRawBytes && summary.usedEncodedArtworkBytes <= availableEncodedBytes
    }

    // MARK: Reading the stages

    /// 盘上各段此刻对不对得上(读清单、文件大小与几十 KB 的小状态,不读大文件)。
    func keptUploadStages(fingerprint: AutomaticUploadFingerprint?) -> KeptUploadStages {
        var stages = KeptUploadStages()
        let rawExportManifest = FileManager.default.fileExists(atPath: keptExportManifestURL.path)
        let rawSnapshotManifest = FileManager.default.fileExists(atPath: keptUploadDirectory.appendingPathComponent("manifest.json").path)
        let exportManifest = keptExportManifest()
        let snapshotManifest = keptUploadManifest()
        let transfer = automaticTransferRecord()
        guard let fingerprint else {
            if rawExportManifest { stages.stale.append("export") }
            if rawSnapshotManifest { stages.stale.append("snapshot") }
            return stages
        }
        if rawExportManifest, exportManifest == nil { stages.stale.append("export") }
        if rawSnapshotManifest, snapshotManifest == nil { stages.stale.append("snapshot") }

        let smallState = persistedSmallStateSnapshot()
        let exportKey = keptExportKey(for: fingerprint, smallState: smallState)
        let baseKey = baseStageKey(for: fingerprint, exportKey: exportKey)
        let exactKey = exactStageKey(baseStageKey: baseKey, library: fingerprint.library)

        if let snapshotManifest {
            let exactMatch = snapshotManifest.stageKey == exactKey
                || (snapshotManifest.stageKey == nil && snapshotManifest.key == keptUploadKey(for: fingerprint))
            if exactMatch {
                stages.snapshot = snapshotManifest
                if let transfer, transfer.stageKey == exactKey { stages.transfer = transfer }
            } else if canSpliceKeptSnapshot(snapshotManifest, fingerprint: fingerprint, baseStageKey: baseKey, smallState: smallState) {
                stages.snapshot = snapshotManifest
            } else {
                stages.stale.append("snapshot")
            }
        }
        if let exportManifest {
            if stages.snapshot == nil, exportManifest.key == exportKey,
               (try? keptExportURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize == exportManifest.byteCount {
                stages.export = exportManifest
                stages.hasPreparationCheckpoint = FileManager.default.fileExists(
                    atPath: keptPreparationDirectory.appendingPathComponent("checkpoint.json").path
                )
            } else {
                stages.stale.append(stages.snapshot == nil ? "export" : "export (superseded)")
            }
        }
        return stages
    }

    func keptExportManifest() -> KeptExportManifest? {
        guard let data = try? Data(contentsOf: keptExportManifestURL),
              let manifest = try? JSONDecoder().decode(KeptExportManifest.self, from: data),
              manifest.formatVersion == 2 else { return nil }
        return manifest
    }

    /// 留着的导出(映射着读);大小不对为 nil。
    func keptExportData(_ manifest: KeptExportManifest) -> Data? {
        guard let data = try? Data(contentsOf: keptExportURL, options: .alwaysMapped), data.count == manifest.byteCount else {
            return nil
        }
        return data
    }

    /// 这一份导出加上非小状态曲库样子当检查点的身份(DL8:`baseStageKey` 不含 `library-cache.json`,小状态变了不作废检查点)。
    func preparationIdentity(export manifest: KeptExportManifest?, exportBytes: Int, baseStageKey: String) -> String {
        let exportPart = manifest.map { "\($0.byteCount)@\($0.exportedAt.timeIntervalSince1970)" } ?? "\(exportBytes)@fresh"
        return exportPart + "|" + baseStageKey
    }

    // MARK: Writing and removing

    /// 存下导出(先写快照、最后写清单)。写不下去时不留,这一次照样往下做。
    @discardableResult
    func keepExport(_ data: Data, key: KeptExportKey, libraryAtExport: FileIdentity, milliseconds: Int) -> KeptExportManifest? {
        let fm = FileManager.default
        do {
            try prepareKeptUploadDirectory()
            try? fm.removeItem(at: keptExportManifestURL)
            try data.write(to: keptExportURL, options: .atomic)
            let manifest = KeptExportManifest(
                key: key, libraryAtExport: libraryAtExport, byteCount: data.count, milliseconds: milliseconds, exportedAt: Date()
            )
            try JSONEncoder().encode(manifest).write(to: keptExportManifestURL, options: .atomic)
            return manifest
        } catch {
            plog("☁️ automatic library upload: the export cannot be kept — \(error.localizedDescription)")
            removeKeptExportAndPreparation()
            return nil
        }
    }

    func prepareKeptUploadDirectory() throws {
        try FileManager.default.createDirectory(at: keptUploadDirectory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var directoryURL = keptUploadDirectory
        try? directoryURL.setResourceValues(values)
    }

    /// 删掉留着的导出与整理检查点(清单先删)。
    func removeKeptExportAndPreparation() {
        let fm = FileManager.default
        try? fm.removeItem(at: keptExportManifestURL)
        try? fm.removeItem(at: keptExportURL)
        PortableSnapshotPreparationStore(directory: keptPreparationDirectory, exportIdentity: "").discard()
    }

    /// 删掉对不上的段(在系统那边传着的那次留到有结果),每样记一行。返回是否真丢掉了不再匹配的旧工作(不算已被快照取代的导出)。
    @discardableResult
    func discardStaleKeptStages(_ stages: KeptUploadStages, reason: String) -> Bool {
        guard !stages.stale.isEmpty else { return false }
        var discardedRealWork = false
        for name in stages.stale {
            noteAutomaticUpload("stage discarded: \(name) — \(reason)", event: "discarded: \(name)")
            if name != "export (superseded)" { discardedRealWork = true }
        }
        if stages.stale.contains(where: { $0.hasPrefix("export") }) { removeKeptExportAndPreparation() }
        if stages.stale.contains("snapshot") { removeKeptSnapshotFiles() }
        return discardedRealWork
    }

    /// 盘上留着的各段一共多少字节(日志用)。
    var keptUploadDiskBytes: Int {
        guard let enumerator = FileManager.default.enumerator(
            at: keptUploadDirectory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total = 0
        for case let url as URL in enumerator {
            total += (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        }
        return total
    }

    static func megabytes(_ bytes: Int) -> String {
        String(format: "%.1fMB", Double(bytes) / 1_048_576)
    }

    // MARK: Measured durations

    /// 本机量到的各段耗时(只用来估还做不做得完下一段)。
    var automaticUploadTimings: AutomaticUploadTimeBudget.Measurements {
        get {
            automaticUploadDefaults.data(forKey: Self.automaticUploadTimingsKey)
                .flatMap { try? JSONDecoder().decode(AutomaticUploadTimeBudget.Measurements.self, from: $0) } ?? .init()
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            automaticUploadDefaults.set(data, forKey: Self.automaticUploadTimingsKey)
        }
    }
}
