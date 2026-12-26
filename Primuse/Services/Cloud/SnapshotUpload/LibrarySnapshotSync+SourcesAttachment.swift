import CloudKit
import Foundation
import PrimuseKit

extension LibrarySnapshotSync {
    /// Sources contain a Synology trusted-device token used to skip TOTP on
    /// this device. Keep that token in the local sources.json, but never put it
    /// into the cross-device snapshot payload.
    ///
    /// When sources overflow the inline budget and fall back to a `CKAsset`,
    /// write to a unique staging file and return its `stagingURL` so callers
    /// remove it in `defer` after CloudKit finishes reading it.
    func attachSourcesSnapshot(
        _ record: CKRecord,
        rawData: Data? = nil,
        gzKey: String,
        assetKey: String,
        inlineLimit: Int = LibrarySnapshotSync.inlineGzLimit
    ) -> SnapshotAttachment {
        guard let raw = rawData ?? (try? Data(contentsOf: sourcesURL)),
              raw.count <= Self.maxSourcesRawBytes,
              let sanitized = Self.sanitizedSourcesData(
                  raw,
                  includeDeviceLocalSources: false
              ) else {
            return SnapshotAttachment(info: "\(gzKey)=no-file", stagingURL: nil)
        }
        if let gz = try? (sanitized as NSData).compressed(using: .zlib) as Data,
           gz.count < min(inlineLimit, Self.inlineGzLimit) {
            record[gzKey] = gz as CKRecordValue
            return SnapshotAttachment(
                info: "\(gzKey)=inline \(gz.count)B",
                stagingURL: nil,
                inlineBytes: gz.count
            )
        }

        let stagingURL = directory.appendingPathComponent(
            ".sources-sync-\(UUID().uuidString).json",
            isDirectory: false
        )
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try sanitized.write(to: stagingURL, options: .atomic)
            record[assetKey] = CKAsset(fileURL: stagingURL)
            return SnapshotAttachment(info: "\(assetKey)=asset", stagingURL: stagingURL)
        } catch {
            try? FileManager.default.removeItem(at: stagingURL)
            return SnapshotAttachment(info: "\(assetKey)=write-failed", stagingURL: nil)
        }
    }
}
