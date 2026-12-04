import Foundation
import PrimuseKit

/// 标记「不喜欢」时记下的元数据快照(`DislikedSongSnapshot`)。
///
/// 存在曲库目录旁边的一个小文件里,按歌曲 id 一首一条,条数跟着「不喜欢」那张歌单走(上限见
/// `DislikedSongSnapshotPolicy.maximumEntries`),不进整库快照。跨设备随「不喜欢」那张歌单的 iCloud 记录走
/// (`PlaylistCloudSyncEnvelope.memberSnapshots`),按发出记录那台设备上的歌曲 id 存;同一个服务器源两台设备
/// 上算出的 id 相同,对得上就用,对不上的(本机文件)只是用不到。
///
/// 歌离开曲库时(用户删歌、音乐源被移除、文件从源里消失),「不喜欢」里那一条换成置灰占位,
/// 占位的元数据先取这份快照,没有快照(这个版本之前标的)就照那首歌此刻的样子。
extension MusicLibrary {
    private nonisolated static let dislikedSnapshotWriteQueue = DispatchQueue(
        label: "com.primuse.library.disliked-song-snapshots",
        qos: .utility
    )

    private var dislikedSongSnapshotsURL: URL {
        snapshotURL.deletingLastPathComponent().appendingPathComponent("library-disliked-song-snapshots.json")
    }

    /// 全部快照(按歌曲 id)。第一次用到时从文件读。
    func dislikedSongSnapshots() -> [String: DislikedSongSnapshot] {
        if let dislikedSongSnapshotsStorage { return dislikedSongSnapshotsStorage }
        var loaded: [String: DislikedSongSnapshot] = [:]
        if let data = try? Data(contentsOf: dislikedSongSnapshotsURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            do {
                loaded = try decoder.decode([String: DislikedSongSnapshot].self, from: data)
            } catch {
                plog("⚠️ Disliked song snapshots unreadable: \(error.localizedDescription)")
            }
        }
        dislikedSongSnapshotsStorage = loaded
        return loaded
    }

    func dislikedSongSnapshot(songID: String) -> DislikedSongSnapshot? {
        dislikedSongSnapshots()[songID]
    }

    /// 标记不喜欢的那一刻记一份;顺手丢掉已经不在「不喜欢」里的旧条目。
    func recordDislikedSnapshot(of song: Song, at date: Date = Date()) {
        guard !song.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var all = dislikedSongSnapshots()
        all[song.id] = DislikedSongSnapshot(
            title: song.title,
            artists: PlaylistEntryMatcher.artists(of: song),
            album: song.albumTitle,
            duration: song.duration > 0 ? song.duration : nil,
            appleMusicCatalogID: DislikedSongSnapshot.appleMusicCatalogID(sourceID: song.sourceID, filePath: song.filePath),
            markedAt: date
        )
        var keep = dislikedSnapshotKeepIDs
        keep.insert(song.id)
        storeDislikedSnapshots(DislikedSongSnapshotPolicy.retained(all, keeping: keep))
    }

    /// 取消不喜欢时把这一首的快照也去掉。
    func forgetDislikedSnapshot(songID: String) {
        var all = dislikedSongSnapshots()
        guard all.removeValue(forKey: songID) != nil else { return }
        storeDislikedSnapshots(all)
    }

    /// 另一台设备经 iCloud 带来的快照:同一首取标记得晚的。留下此刻还在「不喜欢」里(或还在等着对上)的,
    /// 连同这份记录自己的成员 —— 成员表可能要等曲库发布之后才落地(`applyRemotePlaylist` 会排队)。
    func mergeRemoteDislikedSnapshots(_ incoming: [String: DislikedSongSnapshot]?) {
        guard let incoming, !incoming.isEmpty else { return }
        let current = dislikedSongSnapshots()
        let merged = DislikedSongSnapshotPolicy.retained(
            DislikedSongSnapshotPolicy.merging(current, incoming),
            keeping: dislikedSnapshotKeepIDs.union(incoming.keys)
        )
        guard merged != current else { return }
        storeDislikedSnapshots(merged)
    }

    /// 「不喜欢」那张歌单的 iCloud 记录带出去的那份:成员里有快照的。没有时为 nil(记录里不写这个键)。
    func dislikedSnapshotsForSync(memberIDs: [String]) -> [String: DislikedSongSnapshot]? {
        let all = dislikedSongSnapshots()
        guard !all.isEmpty else { return nil }
        var result: [String: DislikedSongSnapshot] = [:]
        for id in memberIDs {
            if let snapshot = all[id] { result[id] = snapshot }
        }
        return result.isEmpty ? nil : result
    }

    /// 歌离开曲库时留下的置灰占位:有快照用快照(带着 ISRC 这些),没有就照这首歌此刻的样子。
    func placeholderForRemovedSong(_ song: Song, origin: String) -> PlaylistPendingEntry {
        if let snapshot = dislikedSongSnapshot(songID: song.id) {
            return snapshot.pendingEntry(formerSongID: song.id, origin: origin)
        }
        return PlaylistPendingEntry(
            title: song.title,
            artists: PlaylistEntryMatcher.artists(of: song),
            album: song.albumTitle,
            duration: song.duration > 0 ? song.duration : nil,
            origin: origin,
            formerSongID: song.id,
            appleMusicCatalogID: DislikedSongSnapshot.appleMusicCatalogID(sourceID: song.sourceID, filePath: song.filePath)
        )
    }

    /// 快照留谁:「不喜欢」此刻的成员,连同从 iCloud 来、还在等着对上的身份。
    private var dislikedSnapshotKeepIDs: Set<String> {
        var ids = Set(playlistSongIDs[Self.dislikedSongsPlaylistID] ?? [])
        for identity in pendingSongIdentities(forPlaylist: Self.dislikedSongsPlaylistID) {
            ids.insert(identity.songID)
        }
        return ids
    }

    private func storeDislikedSnapshots(_ snapshots: [String: DislikedSongSnapshot]) {
        dislikedSongSnapshotsStorage = snapshots
        let url = dislikedSongSnapshotsURL
        Self.dislikedSnapshotWriteQueue.async {
            do {
                if snapshots.isEmpty {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                try encoder.encode(snapshots).write(to: url, options: .atomic)
            } catch {
                plog("⚠️ Disliked song snapshots write failed: \(error.localizedDescription)")
            }
        }
    }
}
