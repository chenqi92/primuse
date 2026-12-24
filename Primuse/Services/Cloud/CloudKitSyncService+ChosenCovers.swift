import CloudKit
import Foundation
import PrimuseKit

#if !os(tvOS)
extension CloudKitSyncService {
    /// 用户挑的封面平时由同步引擎送来,每张只送一次:当时没存下、或者那时的版本还不认得的,引擎不会再送。用得着而本机没有时,
    /// 按内容哈希单独取这一张。nil:没开同步,或者云端也没有。
    func chosenCover(contentID: String) async throws -> Data? {
        guard CloudSyncChannel.isEnabled(.sources), LibraryArtworkContentIDPolicy.isValid(contentID),
              let database = configuredDatabase() else { return nil }
        // 大一点的图存在歌单类型的记录里(见 `songTagEditCoversChanged`)。
        let recordIDs = [
            recordID(recordType: RecordType.songTagEditCover, id: contentID),
            recordID(recordType: RecordType.playlist, id: Self.songCoverAssetPrefix + contentID),
        ]
        let results = try await database.records(for: recordIDs)
        var failure: (any Error)?
        for id in recordIDs {
            switch results[id] {
            case .success(let record)?:
                if let data = record["image"] as? Data { return data }
                if let data = Self.readSongCoverAsset(record, contentID: contentID) { return data }
            case .failure(let error)?:
                switch (error as? CKError)?.code {
                case .unknownItem, .zoneNotFound, .userDeletedZone: break
                default: failure = error
                }
            case nil:
                break
            }
        }
        if let failure { throw failure }
        return nil
    }
}
#endif
