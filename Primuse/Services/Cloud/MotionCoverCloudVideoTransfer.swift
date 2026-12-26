import CloudKit
import CryptoKit
import Foundation
import PrimuseKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

#if !os(tvOS)
/// 自己设的视频动态封面，视频本体在 iCloud 里的上传、下载和删除（#428）。
///
/// 视频不走 CKSyncEngine：引擎拉取时连附件一起下载，没法按设备不收，同一账号下没开同步的设备、
/// Apple TV 也会被迫下载每一段视频，整区重拉时还要再下一遍。所以视频单独放在
/// `CloudKitSyncService.motionCoverVideoZoneID` 区里（引擎拉取时排除），这里只在开着
/// 「iCloud 同步动态封面」时按需单条去传、去取。「谁用哪段视频」的设置记录照旧走引擎。
///
/// 记录借用已部署的 `Playlist` 类型和它的两个字段（不用部署 schema）：说明放 `songIdentities`，
/// 视频放 `songIdentitiesAsset`；记录名和以前一样带 `Playlist/` 前缀，旧版本万一拉到也解不出歌单、会跳过。
/// 视频网络开销大，跟「仅通过 Wi-Fi 下载原始封面」走：开着时只在不计流量的网络上传和下载。
@MainActor
final class MotionCoverCloudVideoTransfer {
    private let database: () -> CKDatabase?
    private let isSyncable: (MotionCoverOwner) -> Bool
    private var passTask: Task<Void, Never>?
    /// 认领 `passTask` 的令牌：关掉同步后旧的一趟还在收尾时，不能把新起的那趟的句柄清掉。
    private var passToken: UInt64 = 0
    private var rerunRequested = false
    private var zoneReady = false
    private var isWaitingForNetwork = false
    private var retryTask: Task<Void, Never>?
    /// 这次运行里云端还没有（别的设备还没传上来）的视频：隔一阵再试，次数有限，下次启动重新算。
    private var missingAttempts: [String: Int] = [:]
    /// 刚取到、还在后台校验安装的视频，别在这期间重复下载。
    private var recentDownloads: [String: Date] = [:]
    /// 已标记 `inCloud == true` 的本机视频上次向云端复核存在性的时刻，防止别的设备误删后永久失联。
    private var verifiedInCloudAt: [String: Date] = [:]
    private var activationObserver: NSObjectProtocol?

    private static let pendingDeletesKey = "primuse.motionCover.pendingCloudVideoDeletes"
    private static let pendingDeleteTimestampsKey = "primuse.motionCover.pendingCloudVideoDeleteTimestamps"
    nonisolated static let deleteGraceInterval: TimeInterval = 24 * 60 * 60
    nonisolated static let presenceVerificationInterval: TimeInterval = 6 * 60 * 60
    private static let missingRetryDelays: [Duration] = [.seconds(60), .seconds(300), .seconds(1_800)]
    private static let recentDownloadWindow: TimeInterval = 10 * 60

    init(database: @escaping () -> CKDatabase?, isSyncable: @escaping (MotionCoverOwner) -> Bool) {
        self.database = database
        self.isSyncable = isSyncable
        #if os(iOS)
        let activation = UIApplication.didBecomeActiveNotification
        #else
        let activation = NSApplication.didBecomeActiveNotification
        #endif
        activationObserver = NotificationCenter.default.addObserver(
            forName: activation, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedulePass() }
        }
    }

    /// 本机设了、换了、移除了：`uploads` 是现在用到的视频，`deleted` 是没有设置再用、要从云端删的。
    func videosChanged(uploads: [String], deleted: [String]) {
        Self.pendingDeleteTimestamps = Self.updatedPendingDeletes(
            existing: Self.pendingDeleteTimestamps,
            uploads: uploads,
            deleted: deleted,
            now: Date()
        )
        schedulePass()
    }

    /// 把要传的、要删的、本机缺的都过一遍。同一时间只跑一趟，跑着时又来的请求合并成跑完再来一趟。
    func schedulePass() {
        guard CloudKitSyncService.isMotionCoverSyncEnabled else { return }
        if passTask != nil {
            rerunRequested = true
            return
        }
        passToken &+= 1
        let token = passToken
        passTask = Task { [weak self] in
            await self?.runPasses(token: token)
        }
    }

    /// 关掉同步：停下正在传的，排着的删除留着，下次打开再做。
    func cancel() {
        passToken &+= 1
        passTask?.cancel()
        passTask = nil
        retryTask?.cancel()
        retryTask = nil
        rerunRequested = false
        missingAttempts = [:]
    }

    private func runPasses(token: UInt64) async {
        repeat {
            rerunRequested = false
            await runPass()
        } while rerunRequested && !Task.isCancelled && passToken == token
        if passToken == token { passTask = nil }
    }

    private func runPass() async {
        guard CloudKitSyncService.isMotionCoverSyncEnabled, let database = database() else { return }
        guard Self.networkAllowsTransfer else {
            waitForNetwork()
            return
        }
        do {
            try await ensureZone(in: database)
        } catch {
            plog("☁️ MotionCover video: zone not ready: \(error.localizedDescription)")
            return
        }
        guard await deletePending(in: database) else { return }
        guard await uploadPending(in: database) else { return }
        await downloadMissing(from: database)
    }

    // MARK: - Steps

    private func ensureZone(in database: CKDatabase) async throws {
        guard !zoneReady else { return }
        let zoneID = CloudKitSyncService.motionCoverVideoZoneID
        let results = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
        if case .failure(let error) = results.saveResults[zoneID] { throw error }
        zoneReady = true
    }

    /// 返回 false：网络、账号这类整趟都做不下去的错误，这趟停下。
    private func deletePending(in database: CKDatabase) async -> Bool {
        let store = MotionCoverStore.shared
        let now = Date()
        let pending = Self.pendingDeleteTimestamps
        let referenced = Set(pending.keys.filter {
            store.isContentReferenced($0) || store.uploadableVideoURL(contentID: $0) != nil
        })
        let plan = Self.evaluatePendingDeletes(
            pending: pending,
            referencedIDs: referenced,
            now: now,
            graceInterval: Self.deleteGraceInterval
        )
        let ids = plan.readyToDelete
        guard !ids.isEmpty else {
            Self.pendingDeleteTimestamps = plan.deferred
            return true
        }
        do {
            let results = try await database.modifyRecords(
                saving: [],
                deleting: ids.map(Self.recordID(contentID:)),
                savePolicy: .ifServerRecordUnchanged,
                atomically: false
            )
            var deletedIDs = Set<String>()
            for (recordID, result) in results.deleteResults {
                guard let contentID = Self.contentID(of: recordID) else { continue }
                switch result {
                case .success:
                    deletedIDs.insert(contentID)
                case .failure(let error):
                    if Self.meansAbsent(error) {
                        deletedIDs.insert(contentID)
                    } else {
                        plog("☁️ MotionCover video: delete \(contentID.prefix(8)) failed: \(error.localizedDescription)")
                    }
                }
            }
            var updated = Self.pendingDeleteTimestamps
            for contentID in deletedIDs where updated[contentID] == pending[contentID] {
                updated.removeValue(forKey: contentID)
            }
            for contentID in referenced where updated[contentID] == pending[contentID] {
                updated.removeValue(forKey: contentID)
            }
            for contentID in deletedIDs {
                store.markVideoInCloud(contentID, false)
                verifiedInCloudAt.removeValue(forKey: contentID)
            }
            Self.pendingDeleteTimestamps = updated
            return true
        } catch {
            return handleBatchError(error, step: "delete")
        }
    }

    /// 跨设备删除保护：周期性用无附件查询复核本机仍在引用且记为 `inCloud` 的视频，
    /// 若被另一台尚未收到绑定的设备删掉则清除 `inCloud` 标记以便下一句 `uploadPending` 自动补传。
    private func verifyReferencedCloudVideos(in database: CKDatabase, owners: [MotionCoverOwner]) async -> Bool {
        let store = MotionCoverStore.shared
        let now = Date()
        for contentID in store.uploadedVideosReferenced(by: owners) {
            guard !Task.isCancelled, CloudKitSyncService.isMotionCoverSyncEnabled else { return false }
            if let checkedAt = verifiedInCloudAt[contentID],
               now.timeIntervalSince(checkedAt) < Self.presenceVerificationInterval {
                continue
            }
            guard Self.networkAllowsTransfer else {
                waitForNetwork()
                return false
            }
            switch await cloudPresence(contentID: contentID, in: database) {
            case .present:
                verifiedInCloudAt[contentID] = now
            case .absent:
                plog("☁️ MotionCover video: \(contentID.prefix(8)) missing in CloudKit while still referenced — scheduling re-upload")
                store.markVideoInCloud(contentID, false)
                verifiedInCloudAt.removeValue(forKey: contentID)
            case .indeterminate:
                continue
            case .stopPass:
                return false
            }
        }
        return true
    }

    /// 本机设置在用、云端还没有的视频，一段一段传。
    private func uploadPending(in database: CKDatabase) async -> Bool {
        let store = MotionCoverStore.shared
        let owners = store.syncOwners.filter(isSyncable)
        guard await verifyReferencedCloudVideos(in: database, owners: owners) else { return false }
        for contentID in store.videosNeedingUpload(usedBy: owners) {
            guard !Task.isCancelled, CloudKitSyncService.isMotionCoverSyncEnabled else { return false }
            guard Self.networkAllowsTransfer else {
                waitForNetwork()
                return false
            }
            guard let url = store.uploadableVideoURL(contentID: contentID),
                  let asset = store.asset(forContentID: contentID),
                  let summary = try? JSONEncoder().encode(asset) else { continue }
            // 先问一下云端有没有（不取附件）：内容哈希相同就是同一段，别的设备传过、或者记账被清掉
            // （整份重传）时，不必把整段视频再传一遍才被「记录已存在」拒掉。
            switch await cloudPresence(contentID: contentID, in: database) {
            case .present:
                store.markVideoInCloud(contentID, true)
                verifiedInCloudAt[contentID] = Date()
                continue
            case .absent, .indeterminate:
                break
            case .stopPass:
                return false
            }
            let record = CKRecord(
                recordType: CloudKitSyncService.RecordType.playlist,
                recordID: Self.recordID(contentID: contentID)
            )
            // 小段说明放在旧版本解歌单时先读的字段里：旧版本解不出、又没有歌单名，就跳过这条，
            // 不会去把附件整段读进内存。按内容哈希命名的文件上传期间不会被改写。
            record[CloudKitSyncService.songIdentitiesField] = summary
            record[CloudKitSyncService.songIdentitiesAssetField] = CKAsset(fileURL: url)
            do {
                let results = try await database.modifyRecords(
                    saving: [record],
                    deleting: [],
                    savePolicy: .ifServerRecordUnchanged,
                    atomically: true
                )
                switch results.saveResults[record.recordID] {
                case .success:
                    store.markVideoInCloud(contentID, true)
                    verifiedInCloudAt[contentID] = Date()
                    plog("☁️ MotionCover video: uploaded \(contentID.prefix(8))")
                case .failure(let error):
                    let code = (error as? CKError)?.code
                    if code == .serverRecordChanged {
                        // 同一段视频（内容哈希相同）别的设备已经传过了。
                        store.markVideoInCloud(contentID, true)
                        verifiedInCloudAt[contentID] = Date()
                    } else if code == .zoneNotFound || code == .userDeletedZone {
                        zoneReady = false
                        rerunRequested = true
                        return false
                    } else if !handleBatchError(error, step: "upload") {
                        return false
                    }
                case nil:
                    break
                }
            } catch {
                guard handleBatchError(error, step: "upload") else { return false }
            }
        }
        return true
    }

    private enum CloudVideoPresence {
        case present
        case absent
        case indeterminate
        case stopPass
    }

    /// 云端有没有这段视频。
    private func cloudPresence(contentID: String, in database: CKDatabase) async -> CloudVideoPresence {
        let recordID = Self.recordID(contentID: contentID)
        do {
            let results = try await database.records(for: [recordID], desiredKeys: [])
            switch results[recordID] {
            case .success:
                return .present
            case .failure(let error):
                if Self.meansAbsent(error) { return .absent }
                return handleBatchError(error, step: "lookup") ? .indeterminate : .stopPass
            case nil:
                return .absent
            }
        } catch {
            return handleBatchError(error, step: "lookup") ? .indeterminate : .stopPass
        }
    }

    /// 别的设备设的、本机还没有文件的视频，一段一段取。
    private func downloadMissing(from database: CKDatabase) async {
        let store = MotionCoverStore.shared
        let now = Date()
        recentDownloads = recentDownloads.filter { now.timeIntervalSince($0.value) < Self.recentDownloadWindow }
        var stillMissing = false
        for contentID in store.videosMissingLocally() {
            guard !Task.isCancelled, CloudKitSyncService.isMotionCoverSyncEnabled else { return }
            guard recentDownloads[contentID] == nil,
                  (missingAttempts[contentID] ?? 0) <= Self.missingRetryDelays.count else { continue }
            guard Self.networkAllowsTransfer else {
                waitForNetwork()
                return
            }
            let recordID = Self.recordID(contentID: contentID)
            do {
                let results = try await database.records(
                    for: [recordID],
                    desiredKeys: [CloudKitSyncService.songIdentitiesAssetField]
                )
                switch results[recordID] {
                case .success(let record):
                    guard let url = (record[CloudKitSyncService.songIdentitiesAssetField] as? CKAsset)?.fileURL else {
                        continue
                    }
                    recentDownloads[contentID] = Date()
                    missingAttempts[contentID] = nil
                    // 取到的文件只保证这一刻在，安装时先在这里硬链接进暂存目录。
                    store.installRemoteVideo(contentID: contentID, from: url)
                    plog("☁️ MotionCover video: downloaded \(contentID.prefix(8))")
                case .failure(let error):
                    if Self.meansAbsent(error) {
                        // 设置先到了，视频那台设备还没传上来（或在等 Wi-Fi）。
                        missingAttempts[contentID, default: 0] += 1
                        stillMissing = true
                    } else if !handleBatchError(error, step: "download") {
                        return
                    }
                case nil:
                    break
                }
            } catch {
                guard handleBatchError(error, step: "download") else { return }
            }
        }
        if stillMissing { scheduleMissingRetry() }
    }

    // MARK: - Retry

    private func scheduleMissingRetry() {
        guard retryTask == nil else { return }
        let attempt = max(1, missingAttempts.values.min() ?? 1)
        let delay = Self.missingRetryDelays[min(attempt, Self.missingRetryDelays.count) - 1]
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.retryTask = nil
            self?.schedulePass()
        }
    }

    /// 只用 Wi-Fi 时在蜂窝网络下：网络一变再试。
    private func waitForNetwork() {
        guard !isWaitingForNetwork else { return }
        isWaitingForNetwork = true
        withObservationTracking {
            _ = NetworkMonitor.shared.pathGeneration
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isWaitingForNetwork = false
                self.schedulePass()
            }
        }
    }

    /// 返回 true：只是这一条的问题，接着做下一条；false：整趟停下，等下一次触发。
    private func handleBatchError(_ error: Error, step: String) -> Bool {
        let ckError = error as? CKError
        switch ckError?.code {
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited,
             .zoneBusy, .notAuthenticated, .quotaExceeded, .accountTemporarilyUnavailable:
            plog("☁️ MotionCover video: \(step) paused: \(error.localizedDescription)")
            if let seconds = ckError?.retryAfterSeconds, seconds > 0, seconds < 3_600 {
                retryTask?.cancel()
                retryTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(seconds))
                    guard !Task.isCancelled else { return }
                    self?.retryTask = nil
                    self?.schedulePass()
                }
            }
            return false
        case .zoneNotFound, .userDeletedZone:
            zoneReady = false
            return false
        default:
            plog("☁️ MotionCover video: \(step) failed: \(error.localizedDescription)")
            return true
        }
    }

    // MARK: - Helpers

    private static var networkAllowsTransfer: Bool {
        let network = NetworkMonitor.shared
        guard network.isReachable else { return false }
        return !AnimatedArtworkPreferences.shared.animatedArtworkUnmeteredOnly || network.isOnUnmeteredNetwork
    }

    private static func meansAbsent(_ error: Error) -> Bool {
        switch (error as? CKError)?.code {
        case .unknownItem, .zoneNotFound, .userDeletedZone: return true
        default: return false
        }
    }

    static func recordID(contentID: String) -> CKRecord.ID {
        CKRecord.ID(
            recordName: "\(CloudKitSyncService.RecordType.playlist)/\(MotionCoverCloudRecordID.video(contentID: contentID))",
            zoneID: CloudKitSyncService.motionCoverVideoZoneID
        )
    }

    static func contentID(of recordID: CKRecord.ID) -> String? {
        let prefix = "\(CloudKitSyncService.RecordType.playlist)/"
        guard recordID.recordName.hasPrefix(prefix) else { return nil }
        return MotionCoverCloudRecordID.videoContentID(String(recordID.recordName.dropFirst(prefix.count)))
    }

    nonisolated static func updatedPendingDeletes(
        existing: [String: TimeInterval],
        uploads: [String],
        deleted: [String],
        now: Date
    ) -> [String: TimeInterval] {
        var next = existing
        let timestamp = now.timeIntervalSince1970
        for id in deleted where next[id] == nil {
            next[id] = timestamp
        }
        for id in uploads {
            next.removeValue(forKey: id)
        }
        return next
    }

    nonisolated static func evaluatePendingDeletes(
        pending: [String: TimeInterval],
        referencedIDs: Set<String>,
        now: Date,
        graceInterval: TimeInterval = deleteGraceInterval
    ) -> (readyToDelete: [String], deferred: [String: TimeInterval]) {
        let cutoff = now.timeIntervalSince1970 - max(0, graceInterval)
        var ready: [String] = []
        var deferred: [String: TimeInterval] = [:]
        for (contentID, requestedAt) in pending {
            guard !referencedIDs.contains(contentID) else { continue }
            if requestedAt <= cutoff {
                ready.append(contentID)
            } else {
                deferred[contentID] = requestedAt
            }
        }
        return (ready.sorted(), deferred)
    }

    private static var pendingDeleteTimestamps: [String: TimeInterval] {
        get {
            let defaults = UserDefaults.standard
            var stored = (defaults.dictionary(forKey: pendingDeleteTimestampsKey) as? [String: TimeInterval]) ?? [:]
            if let legacy = defaults.stringArray(forKey: pendingDeletesKey), !legacy.isEmpty {
                let now = Date().timeIntervalSince1970
                for id in legacy where stored[id] == nil { stored[id] = now }
                defaults.removeObject(forKey: pendingDeletesKey)
                if !stored.isEmpty { defaults.set(stored, forKey: pendingDeleteTimestampsKey) }
            }
            return stored
        }
        set {
            let defaults = UserDefaults.standard
            defaults.removeObject(forKey: pendingDeletesKey)
            if newValue.isEmpty {
                defaults.removeObject(forKey: pendingDeleteTimestampsKey)
            } else {
                defaults.set(newValue, forKey: pendingDeleteTimestampsKey)
            }
        }
    }
}
#endif
