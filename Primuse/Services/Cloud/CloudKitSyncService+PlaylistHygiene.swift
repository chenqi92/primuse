import CloudKit
import Foundation
import PrimuseKit

extension CloudKitSyncService {
    /// CloudKit 单条记录内联字段总量上限约 1 MB。超过此估算字节数时截断内联 `songIDs`,
    /// 把完整曲目表与身份信封放进 `CKAsset`,避免超大歌单反复触发 `CKError.limitExceeded`。
    nonisolated static let playlistInlineSongIDsByteLimit = 400_000

    nonisolated static func inlineSongIDsUTF8Cost(_ songIDs: [String]) -> Int {
        songIDs.reduce(0) { $0 + $1.utf8.count + 16 }
    }

    nonisolated static func cappedInlineSongIDs(
        _ songIDs: [String],
        byteLimit: Int = playlistInlineSongIDsByteLimit
    ) -> (inline: [String], truncated: Bool) {
        guard byteLimit > 0 else { return ([], !songIDs.isEmpty) }
        var inline: [String] = []
        var bytes = 0
        for id in songIDs {
            let cost = id.utf8.count + 16
            if bytes + cost > byteLimit {
                return (inline, true)
            }
            inline.append(id)
            bytes += cost
        }
        return (inline, false)
    }

    /// 借用 `Playlist` 记录类型同步的动态封面、封面附件、自定义封面与镜像歌单都不是用户歌单,
    /// 不得写入 `playlistSyncBaseSongIDs`。
    nonisolated static func isRealUserPlaylistRecordID(_ id: String) -> Bool {
        !MirrorPlaylistIdentity.isMirrorPlaylist(id)
            && LibraryArtworkOwner.fromCloudRecordID(id) == nil
            && !MotionCoverCloudRecordID.isMotionCover(id)
            && songCoverAssetContentID(id) == nil
    }

    nonisolated static func playlistEnvelopeDirectoryURL(relativeTo stateURL: URL) -> URL {
        stateURL.deletingLastPathComponent()
            .appendingPathComponent("cloudkit-playlist-envelopes", isDirectory: true)
    }

    nonisolated static func playlistEnvelopeAssetURL(
        for playlistID: String,
        relativeTo stateURL: URL
    ) -> URL {
        let directory = playlistEnvelopeDirectoryURL(relativeTo: stateURL)
        let fileName = playlistID.replacingOccurrences(of: "/", with: "_") + ".json"
        return directory.appendingPathComponent(fileName, isDirectory: false)
    }

    func stagePlaylistEnvelopeAsset(_ data: Data, playlistID: String) -> URL? {
        let url = Self.playlistEnvelopeAssetURL(for: playlistID, relativeTo: stateURL)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            plog("CloudKitSync: staging playlist envelope asset failed id=\(playlistID.prefix(8))…: \(error.localizedDescription)")
            return nil
        }
    }

    func removeStagedPlaylistEnvelopeAsset(for playlistID: String) {
        let url = Self.playlistEnvelopeAssetURL(for: playlistID, relativeTo: stateURL)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func removeStagedPlaylistEnvelopeAsset(forDeletedRecordID recordID: CKRecord.ID) {
        guard let id = parseLocalID(from: recordID, recordType: RecordType.playlist),
              Self.isRealUserPlaylistRecordID(id) else { return }
        removeStagedPlaylistEnvelopeAsset(for: id)
    }

    /// 填充歌单记录的 `songIDs` 与信封字段(内联或 CKAsset),超限时截断内联 `songIDs` 并把完整列表放进附件;
    /// 歌单缩回内联阈值以内时顺手清掉先前留下的暂存附件文件。
    func populatePlaylistMembershipFields(
        record: CKRecord,
        playlist: Playlist,
        songIDs: [String],
        identities: [SongIdentity],
        memberSnapshots: [String: DislikedSongSnapshot]?
    ) -> Bool {
        let capped = Self.cappedInlineSongIDs(songIDs)
        record["songIDs"] = capped.inline
        let envelope = PlaylistCloudSyncEnvelope(
            playlist: playlist,
            songIdentities: identities,
            memberSnapshots: memberSnapshots,
            songIDs: capped.truncated ? songIDs : nil
        )
        guard let data = try? JSONEncoder().encode(envelope) else {
            return !capped.truncated
        }
        let inlineSongIDsBytes = Self.inlineSongIDsUTF8Cost(capped.inline)
        if capped.truncated
            || data.count > Self.playlistEnvelopeInlineLimit
            || inlineSongIDsBytes + data.count > Self.playlistEnvelopeInlineLimit {
            guard let assetURL = stagePlaylistEnvelopeAsset(data, playlistID: playlist.id) else {
                return false
            }
            record[Self.songIdentitiesField] = nil
            record[Self.songIdentitiesAssetField] = CKAsset(fileURL: assetURL)
        } else {
            record[Self.songIdentitiesField] = data
            record[Self.songIdentitiesAssetField] = nil
            removeStagedPlaylistEnvelopeAsset(for: playlist.id)
        }
        return true
    }

    /// 解析歌单记录携带的完整 `songIDs`:优先取附件/信封里记录的完整列表(应对内联截断),否则取内联字段。
    func resolvedPlaylistSongIDs(from record: CKRecord, stagedEnvelopeURL: URL? = nil) -> [String] {
        let envelopeData = (record[Self.songIdentitiesField] as? Data)
            ?? (record[Self.songIdentitiesAssetField] as? CKAsset)?.fileURL.flatMap { try? Data(contentsOf: $0) }
            ?? stagedEnvelopeURL.flatMap { try? Data(contentsOf: $0) }
        if let data = envelopeData,
           let envelope = try? JSONDecoder().decode(PlaylistCloudSyncEnvelope.self, from: data) {
            if let full = envelope.songIDs { return full }
            if record[Self.songIdentitiesAssetField] != nil, !envelope.songIdentities.isEmpty {
                return envelope.songIdentities.map(\.songID)
            }
        }
        return (record["songIDs"] as? [String]) ?? []
    }

    /// 歌单记录保存成功:仅对真实用户歌单记录基线,并在读取完信封后清理暂存附件文件。
    func acknowledgeSavedPlaylistRecord(_ record: CKRecord) {
        guard record.recordType == RecordType.playlist,
              let id = parseLocalID(from: record.recordID, recordType: RecordType.playlist),
              Self.isRealUserPlaylistRecordID(id) else { return }
        let stagedURL = Self.playlistEnvelopeAssetURL(for: id, relativeTo: stateURL)
        let songIDs = resolvedPlaylistSongIDs(from: record, stagedEnvelopeURL: stagedURL)
        removeStagedPlaylistEnvelopeAsset(for: id)
        library.markPlaylistSynced(id: id, songIDs: songIDs)
    }

    /// 处理远端区删除事件:覆盖共享区退出、`PrimuseSync` 重建重传以及所有者 `PrimuseFamily` 重建重传。
    @MainActor
    func handleFetchedDatabaseZoneDeletions(
        _ deletedZoneIDs: [CKRecordZone.ID],
        syncEngine: CKSyncEngine
    ) {
        if let shared = Self.participantSharedZoneID,
           deletedZoneIDs.contains(shared) {
            plog("CloudKitSync: shared family zone was removed by its owner — leaving the share")
            isParticipantOfShare = false
            Self.participantSharedZoneID = nil
            Self.familySharingEnabled = false
            sharedEngine = nil
            stateWriter.removeItem(at: sharedStateURL)
        }
        var shouldReseed = false
        if deletedZoneIDs.contains(Self.zoneID) {
            plog("CloudKitSync: PrimuseSync zone was deleted remotely — recreating + re-seeding")
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
            shouldReseed = true
        }
        if Self.familySharingEnabled && !isParticipantOfShare,
           deletedZoneIDs.contains(Self.familyZoneID) {
            plog("CloudKitSync: PrimuseFamily zone was deleted remotely — recreating + re-seeding")
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.familyZoneID))])
            shouldReseed = true
        }
        if shouldReseed {
            clearSystemFieldsCache()
            didCompleteInitialUpload = false
            scheduleInitialUpload()
        }
    }
}
