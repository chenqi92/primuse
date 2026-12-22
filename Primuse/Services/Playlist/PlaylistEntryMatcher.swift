import Foundation
import PrimuseKit

/// 曲库一侧的匹配器：导入别处的歌单、以及歌单里置灰条目的自动点亮，都用它把
/// 「一首外来的歌」对到曲库里。规则本身在 `ExternalTrackMatchPolicy`（Kit，可在 Linux 测），
/// 这里只负责把 `Song` 喂进去、在多份候选里挑一份。
///
/// 建索引要对整库做一次繁简/全半角归一化，必须在后台跑。`keyCache` 让同一首歌
/// 在元数据没变之前只归一化一次，扫描期间反复重建索引也不会整库重算。
struct PlaylistEntryMatcher: Sendable {
    struct Match: Sendable {
        /// 规则判为「就是它」的歌，按音质从高到低。
        // crash-pattern: allow library-array-property matched candidates for a single playlist entry sorted by audio quality
        var confident: [Song] = []
        /// 只够得上「可能是」的歌，按曲库顺序。
        // crash-pattern: allow library-array-property probable fallback candidates for a single playlist entry
        var probable: [Song] = []

        var best: Song? { confident.first }
        var suggestion: Song? { confident.first ?? probable.first }
    }

    // crash-pattern: allow library-array-property candidate songs pre-filtered to core titles of the playlist entries being matched
    private let songs: [Song]
    private let index: ExternalTrackMatchIndex<Int>
    private let serverItems: [String: [String: Int]]

    init(
        songs: [Song], keyCache: PlaylistEntryMatchKeyCache? = nil,
        matching subjects: [ExternalTrackMatchPolicy.Subject]? = nil,
        isCancelled: () -> Bool = { false }
    ) {
        let songs = subjects.map {
            Self.candidates(in: songs, matching: $0, isCancelled: isCancelled)
        } ?? songs
        self.songs = songs
        var keyed: [(id: Int, key: ExternalTrackMatchPolicy.Key)] = []
        var serverItems: [String: [String: Int]] = [:]
        keyed.reserveCapacity(songs.count)
        for (offset, song) in songs.enumerated() {
            if offset.isMultiple(of: 64), isCancelled() { break }
            let prepared = autoreleasepool {
                (
                    key: keyCache?.key(for: song) ?? ExternalTrackMatchPolicy.Key(Self.subject(of: song)),
                    itemID: ServerPlaylistIdentity.serverItemID(fromFilePath: song.filePath)
                )
            }
            keyed.append((offset, prepared.key))
            if let itemID = prepared.itemID,
               serverItems[song.sourceID]?[itemID] == nil {
                serverItems[song.sourceID, default: [:]][itemID] = offset
            }
        }
        index = ExternalTrackMatchIndex(keyed: isCancelled() ? [] : keyed)
        self.serverItems = serverItems
    }

    /// Metadata matches always share the normalized title. Pending entries have
    /// already resolved exact IDs, so their index only needs those title buckets.
    private static func candidates(
        in songs: [Song], matching subjects: [ExternalTrackMatchPolicy.Subject],
        isCancelled: () -> Bool
    ) -> [Song] {
        let titles = Set(subjects.map { ExternalTrackMatchPolicy.normalizedCoreTitle($0.title) })
            .subtracting([""])
        guard !titles.isEmpty else { return [] }
        var candidates: [Song] = []
        for (offset, song) in songs.enumerated() {
            if offset.isMultiple(of: 64), isCancelled() { return [] }
            let matches = autoreleasepool {
                titles.contains(ExternalTrackMatchPolicy.normalizedCoreTitle(song.title))
            }
            if matches { candidates.append(song) }
        }
        return candidates
    }

    var isEmpty: Bool { songs.isEmpty }

    static func fileMetadataMatches(_ song: Song, title: String, artist: String?) -> Bool {
        let expected = ExternalTrackMatchPolicy.Key(.init(title: title, artists: artist.map { [$0] } ?? [], duration: nil))
        let actual = ExternalTrackMatchPolicy.Key(subject(of: song))
        return expected.isMatchable && !expected.artistTokens.isEmpty
            && expected.artistTokens == actual.artistTokens
            && ExternalTrackMatchPolicy.normalize(title) == ExternalTrackMatchPolicy.normalize(song.title)
    }

    func matchPending(_ entry: PlaylistPendingEntry) -> Match {
        if entry.origin == "file", entry.duration == nil {
            // 和文件导入时一致，只有歌名、歌手都吻合而且唯一才自动认领。
            let matches = match(entry.matchSubject).confident.filter {
                Self.fileMetadataMatches($0, title: entry.title, artist: entry.artistLine)
            }
            if matches.count == 1 { return Match(confident: matches) }
        }
        return matchImportedTrack(ExternalPlaylistTrack(
            title: entry.title, artists: entry.artists, album: entry.album, duration: entry.duration
        ))
    }

    func matchImportedTrack(_ track: ExternalPlaylistTrack) -> Match {
        var suggestions: [Song] = []
        var confirmed: [String: Song] = [:]
        for subject in track.matchSubjects {
            let entry = PlaylistPendingEntry(title: subject.title, artists: subject.artists,
                                             album: track.album, duration: subject.duration)
            if let song = matchServerEntry(entry) { confirmed[song.id] = song }
            let candidates = match(subject)
            suggestions += candidates.confident + candidates.probable
        }
        if confirmed.count == 1, let song = confirmed.values.first { return Match(confident: [song]) }
        var seen = Set<String>()
        return Match(probable: suggestions.filter { seen.insert($0.id).inserted })
    }

    /// 镜像不能让用户手动纠正成员，所以跨源替代要求唯一且资料完整的候选。
    func matchServerEntry(_ entry: PlaylistPendingEntry) -> Song? {
        if let sourceID = entry.serverSourceID, let itemID = entry.externalID,
           let offset = serverItems[sourceID]?[itemID] {
            return songs[offset]
        }
        // 章节标题经常重复，书单只按同源章节身份补齐。
        guard entry.origin != MusicSourceType.tingReader.rawValue else { return nil }
        let key = ExternalTrackMatchPolicy.Key(entry.matchSubject)
        guard ServerCatalogMetadataInspectionPolicy.hasUsableTitle(entry.title),
              key.isMatchable, !key.artistTokens.isEmpty, key.duration != nil else { return nil }
        let title = ExternalTrackMatchPolicy.normalize(entry.title)
        let album = entry.album.map(ExternalTrackMatchPolicy.normalize).flatMap { $0.isEmpty ? nil : $0 }
        let candidates = match(entry.matchSubject).confident.filter { song in
            let candidate = ExternalTrackMatchPolicy.Key(Self.subject(of: song))
            guard song.sourceID != entry.serverSourceID,
                  candidate.duration != nil,
                  candidate.artistTokens == key.artistTokens,
                  ExternalTrackMatchPolicy.normalize(song.title) == title else { return false }
            if let album {
                return song.albumTitle.map(ExternalTrackMatchPolicy.normalize) == album
            }
            return true
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    func match(_ subject: ExternalTrackMatchPolicy.Subject) -> Match {
        var result = Match()
        for hit in index.matches(for: subject) {
            let song = songs[hit.id]
            if hit.verdict == .confident {
                result.confident.append(song)
            } else {
                result.probable.append(song)
            }
        }
        result.confident.sort {
            DuplicateDetector.qualityScore(of: $0) > DuplicateDetector.qualityScore(of: $1)
        }
        return result
    }

    /// 同一条的几种读法（视频标题「A - B」的两种顺序等）：有一种够得上「就是它」就用那种，
    /// 否则取第一种有「可能是」候选的。
    func match(anyOf subjects: [ExternalTrackMatchPolicy.Subject]) -> Match {
        var fallback = Match()
        for subject in subjects {
            let result = match(subject)
            if !result.confident.isEmpty { return result }
            if fallback.probable.isEmpty, !result.probable.isEmpty { fallback = result }
        }
        return fallback
    }

    static func subject(of song: Song) -> ExternalTrackMatchPolicy.Subject {
        .init(title: song.title, artists: artists(of: song), duration: song.duration)
    }

    /// 源给了多值歌手字段就用它，否则用歌手文本；都没有才退到专辑艺术家。
    static func artists(of song: Song) -> [String] {
        ExternalTrackMatchPolicy.artists(of: song)
    }
}

/// 每首歌归一化后的匹配键缓存。键随标题/歌手/时长变化失效。
///
/// 有上限(`capacity`):整个源、整库那么多的匹配(源的歌单同步、导入)超出的部分现算、不记,缓存不随曲库长大。
/// 歌曲模型放掉、退到后台放能重建的缓存时整份清掉(`MusicLibrary.releaseRebuildableCaches`)。
final class PlaylistEntryMatchKeyCache: @unchecked Sendable {
    /// 至多记这么多首。
    static let capacity = LibraryScale.maxMaterializedRows

    private struct Entry {
        let fingerprint: Fingerprint
        let key: ExternalTrackMatchPolicy.Key
    }

    private struct Fingerprint: Equatable {
        let title: String
        let sourceArtists: [String]?
        let artist: String?
        let albumArtist: String?
        let duration: Double
    }

    private let lock = NSLock()
    // crash-pattern: allow song-id-collection-property 至多 `capacity`(5,000)首,超出的现算不记
    private var entries: [String: Entry] = [:]

    func key(for song: Song) -> ExternalTrackMatchPolicy.Key {
        let fingerprint = Fingerprint(title: song.title, sourceArtists: song.sourceArtistNames,
                                      artist: song.artistName, albumArtist: song.albumArtistName, duration: song.duration)
        lock.lock()
        if let cached = entries[song.id], cached.fingerprint == fingerprint {
            lock.unlock()
            return cached.key
        }
        lock.unlock()
        let key = ExternalTrackMatchPolicy.Key(PlaylistEntryMatcher.subject(of: song))
        lock.lock()
        if entries.count < Self.capacity || entries[song.id] != nil {
            entries[song.id] = Entry(fingerprint: fingerprint, key: key)
        }
        lock.unlock()
        return key
    }

    /// 记着几首(测试与诊断)。
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    /// 整份清掉(能重建:用到时现算)。
    func removeAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }

    /// 只留下仍在曲库里的歌，免得删掉的源一直占着内存。
    func retain(songIDs: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        guard entries.count > songIDs.count else { return }
        entries = entries.filter { songIDs.contains($0.key) }
    }
}

extension MusicLibrary {
    /// 预览和实际写入使用同一份合并规则。导入「我喜欢」还要单独通知收藏变更。
    func playlistImportMergePlan(
        _ members: [PlaylistImportMember], intoPlaylist playlistID: String,
        storedRow: ((String) -> Song?)? = nil, importingLikes: Bool = false
    ) -> PlaylistImportMergePolicy.Plan? {
        guard let playlist = allPlaylists.first(where: { $0.id == playlistID }),
              !playlist.isDeleted, playlist.allowsManualSongMembership,
              (playlistID == Self.likedSongsPlaylistID) == importingLikes else { return nil }
        typealias Member = PlaylistImportMergePolicy.Member
        let waiting = pendingCloudEntries(forPlaylist: playlistID)
        let lookup = storedRow ?? storedSong(id:)
        let cache = playlistEntryMatchKeyCache
        let existing = (playlistSongIDs[playlistID] ?? []).map { id -> Member in
            if let entry = playlistPendingEntries[id] ?? waiting[id] { return Member(pending: entry) }
            return Member(id: id, key: lookup(id).map { cache.key(for: $0) })
        }
        let incoming = members.compactMap { member -> Member? in
            switch member {
            case .song(let id, let importKey):
                guard let song = lookup(id) else { return nil }
                return Member(id: id, key: cache.key(for: song), importKey: importKey)
            case .pending(let entry):
                return Member(pending: entry)
            }
        }
        return PlaylistImportMergePolicy.plan(existing: existing, incoming: incoming)
    }
}
