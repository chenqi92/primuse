import CloudKit
import Foundation
import PrimuseKit

// MARK: - Step 1 of the whole-library upload: this device's library record

/// 整库上传的第一步(从 `performUploadNowResult` 原样搬出来,DL7):本机的曲库记录。显式上传与小曲库照旧;自动上传的大附件
/// 交给系统的长时操作(`saveDeviceLibraryRecordInTheSystem`)。返回日志里的那段 `library=…`。
extension LibrarySnapshotSync {
    #if DEBUG
    /// 测试:多大的快照交给系统的长时操作(默认:超过内联上限 8 MiB,一定走附件的)。
    nonisolated(unsafe) static var longLivedTransferMinimumBytesForTesting: Int?
    #endif

    var longLivedTransferMinimumBytes: Int {
        #if DEBUG
        if let bytes = Self.longLivedTransferMinimumBytesForTesting { return bytes }
        #endif
        return Self.maxInlineSnapshotInputBytes
    }

    func saveDeviceLibraryRecord(
        _ upload: PreparedLibraryUpload, uploadsLibrary: Bool, libraryKeys: [String], owner: SnapshotUploadOwner,
        database: any LibrarySnapshotUploadDatabase
    ) async -> Result<String, AppleTVTransferFailure> {
        let preparedSnapshot = upload.snapshot
        let libraryData = preparedSnapshot.data
        let fm = FileManager.default
        // 1. 本机的曲库记录。
        var libInfo = "library=none"
        if uploadsLibrary {
            // DL7:自动上传、附件是留着的快照(超过内联上限,一定走 CKAsset)时交给系统的长时操作,App 挂起了也接着传。
            if owner == .automatic, upload.keptFileURL != nil, libraryData.count > longLivedTransferMinimumBytes,
               let longLived = longLivedUploadDatabase {
                return await saveDeviceLibraryRecordInTheSystem(upload, libraryKeys: libraryKeys, database: longLived)
            }
            let deviceRecord: CKRecord
            do {
                deviceRecord = try await database.fetchUploadRecord(deviceRecordID)
            } catch is CancellationError {
                return .failure(.cancelled)
            } catch {
                // crash-pattern: allow cloud-record-invented-after-failed-read 这条记录只有本机写,下面整份重写它的每个字段,没有别的设备的内容可丢
                deviceRecord = CKRecord(recordType: recordType, recordID: deviceRecordID)
            }
            guard !Task.isCancelled else { return .failure(.cancelled) }
            for key in libraryKeys { deviceRecord[key] = nil }
            // 一条记录的非附件字段合计不能超过 1MB: 曲库先占, 歌词只能用剩下的额度。
            var deviceBudget = Self.inlineRecordBudget
            // 整库快照走【内联 gzip Data】而非 CKAsset:实测 tvOS 下 CKAsset 的字节经常
            // 下载失败,而内联 Data(和凭据同通道)稳定可靠。压缩后超 ~800KB 才回退 CKAsset。
            guard let libraryAttachment = attachSnapshot(
                deviceRecord,
                data: libraryData,
                gzKey: "libraryGz",
                assetKey: "library",
                inlineLimit: deviceBudget,
                assetFileURL: upload.keptFileURL
            ) else {
                guard !Task.isCancelled else { return .failure(.cancelled) }
                plog("LibrarySnapshotSync: cannot stage library snapshot, keeping cloud record unchanged")
                return .failure(.snapshotPreparationFailed)
            }
            defer {
                if let stagingURL = libraryAttachment.stagingURL {
                    try? fm.removeItem(at: stagingURL)
                }
            }
            libInfo = libraryAttachment.info
            deviceBudget -= libraryAttachment.inlineBytes
            // 歌词:把本机已抓到的歌词(MetadataAssetStore 里的 .json)随快照传给 TV。
            if let lyrics = Self.gatherInlineLyricsBlob(
                allowedFileNames: preparedSnapshot.eligibleLyricsFileNames,
                inlineLimit: deviceBudget
            ) {
                deviceRecord["lyricsGz"] = lyrics.gz as CKRecordValue
                libInfo += "; lyricsGz=\(lyrics.gz.count)B files=\(lyrics.snapshot.fileCount) skipped=\(lyrics.snapshot.skippedFileCount)"
            }
            deviceRecord["modifiedAt"] = Date() as CKRecordValue
            guard !Task.isCancelled else { return .failure(.cancelled) }
            var deviceOutcome = await saveChangedRecord(deviceRecord, in: database)
            if case .conflict(let serverRecord) = deviceOutcome {
                // 只有本机会写这条记录, 冲突只可能是本机另一次上传: 以这份为准重试一次。
                for key in libraryKeys + ["modifiedAt"] {
                    serverRecord[key] = deviceRecord[key]
                }
                deviceOutcome = await saveChangedRecord(serverRecord, in: database)
            }
            switch deviceOutcome {
            case .success:
                break
            case .conflict:
                plog("LibrarySnapshotSync: device library upload conflict persisted after retry")
                return .failure(.cloudConflict)
            case .failure(let error):
                plog("LibrarySnapshotSync: device library upload failed — \(error?.localizedDescription ?? "no per-record result")")
                if Self.isCancellation(error) { return .failure(.cancelled) }
                if let schemaFailure = Self.schemaFailure(error) {
                    return .failure(schemaFailure)
                }
                return .failure(.cloudUploadFailed(detail: Self.diagnosticDetail(error)))
            }
        } else {
            do {
                try await database.deleteUploadRecord(deviceRecordID)
                libInfo = "library=removed-own-record"
            } catch let error as CKError where error.code == .unknownItem {
                // 本来就没有。
            } catch is CancellationError {
                return .failure(.cancelled)
            } catch {
                plog("LibrarySnapshotSync: removing the device library record failed — \(error.localizedDescription)")
            }
        }
        return .success(libInfo)
    }
}
