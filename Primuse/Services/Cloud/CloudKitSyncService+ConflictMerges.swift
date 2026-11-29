import CloudKit
import Foundation
import PrimuseKit

// MARK: - 歌单与播放记录的冲突合并不占用歌曲模型(S7c)

/// iCloud 上的歌单与播放记录两边都改过时要合并:拉到一条本机还有待传的记录(`applyFetchedRecord`),或者本机这条保存撞上了
/// 服务器上更新的一份(`handleFailedSave` → `resolveServerRecordChanged`)。合并按成员身份认本机的歌(`mergeRemotePlaylist`、
/// `mergeRemotePlaybackHistory`),以前这两种都要整库数组,一律占用模型。现在与拉到的普通歌单记录一样(CK-b):模型不在内存里时
/// 先在主线程外从曲库目录读好这些身份的候选,落地时装上;候选答不了才占用。启动时、每一次推送后都会碰上,是最常见的一类。
extension CloudKitSyncService {
    /// 与本机那份合并时要认的身份:播放记录是服务器那份带的身份(没有身份的旧记录合并时不认歌,不用候选);歌单是服务器那份的
    /// 身份(旧记录只有 id 时同合并那样补成只带 id 的身份),再加上这张歌单还在等认领的身份(合并之前先把本机成员里它们占着的
    /// id 换成认出来的歌)。镜像歌单合并时只撤掉本机那份,不认歌。
    func conflictMergeIdentities(_ server: CKRecord) -> [SongIdentity]? {
        if server.recordType == RecordType.playbackHistory {
            return decodeIdentities(server[Self.songIdentitiesField] as? Data)
        }
        guard server.recordType == RecordType.playlist, let payload = decodePlaylistPayload(server),
              !MirrorPlaylistIdentity.isMirrorPlaylist(payload.playlist.id) else { return nil }
        let serverIdentities = payload.identities ?? ((server["songIDs"] as? [String]) ?? []).map {
            SongIdentity(songID: $0, title: "", artistName: nil, duration: 0, cloudAccountID: nil, filePath: "")
        }
        return serverIdentities + library.waitingSongIdentities(forPlaylist: payload.playlist.id)
    }

    /// 一批保存失败的落地计划。歌单与播放记录:撞上服务器更新的一份时(`existingRecordConflict`)与拉到一条有待传的记录同样
    /// 分类,带上合并要的身份;别的失败(条目没了要撤本机那份、网络、配额)只看记录本身的类别。别的类型同以前
    /// (`add(failedSaveOf:)`)。有身份要认、模型又不在内存里时,在主线程外从目录读好候选(同 `receivePlan`)。
    func failedSavePlan(_ failures: [(record: CKRecord, error: CKError)]) async -> ReceivePlan {
        var plan = ReceivePlan()
        var conflicts: [CKRecord] = []
        for failure in failures {
            let type = failure.record.recordType
            guard type == RecordType.playlist || type == RecordType.playbackHistory else {
                plan.add(failedSaveOf: type)
                continue
            }
            if let server = Self.existingRecordConflict(failure.error, local: failure.record) {
                conflicts.append(server)
            } else {
                plan.add(fetched: failure.record, pendingSave: true) { nil }
            }
        }
        return await conflictPlan(conflicts, into: plan)
    }

    /// 这几条服务器那份要与本机合并:分类、身份,模型不在内存里时备好候选。
    func conflictPlan(_ servers: [CKRecord], into existing: ReceivePlan = ReceivePlan()) async -> ReceivePlan {
        var plan = existing
        for server in servers {
            plan.add(fetched: server, pendingSave: true) { conflictMergeIdentities(server) }
        }
        guard !plan.needsSongModel, !plan.identities.isEmpty else { return plan }
        if !library.isUsable { await library.whenUsable() }
        if !library.isReady {
            plan.resolution = await library.prepareCatalogIdentityResolution(for: plan.identities)
        }
        return plan
    }

    #if DEBUG
    /// 测试:这几对记录走冲突合并(同 `resolveServerRecordChanged` 里歌单与播放记录那两支),占不占用按同一份计划。
    /// 真的冲突要服务器给的 changeTag,测试造不出来,所以直接交「本机那份、服务器那份」。返回那份计划。
    @discardableResult
    func mergeConflictsForTesting(_ pairs: [(local: CKRecord, server: CKRecord)]) async -> ReceivePlan {
        let plan = await conflictPlan(pairs.map(\.server))
        await applyingEngineEvent(needsSongModel: { self.receiveNeedsSongModel(plan) || self.library.hasQueuedMutations }) {
            self.library.resolvingRemoteIdentities(plan.resolution) {
                for (local, server) in pairs {
                    if server.recordType == RecordType.playbackHistory {
                        self.mergePlaybackHistoryRecord(local: local, server: server)
                    } else {
                        self.mergePlaylistRecord(local: local, server: server)
                    }
                }
            }
            self.flushCoalescedRemoteWrites()
        }
        return plan
    }
    #endif
}
