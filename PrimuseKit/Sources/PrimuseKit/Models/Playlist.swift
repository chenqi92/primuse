import Foundation
import GRDB

public struct Playlist: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var descriptionText: String
    /// 从艺人页创建的自制精选沿用艺人收藏的跨设备身份，歌单改名不改变归属。
    public var artistSelectionKey: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var coverArtPath: String?
    /// `coverArtPath` is an upstream or user-provided playlist image rather
    /// than the legacy automatic copy of a member song's cover reference.
    /// Older snapshots decode this as `false`, so stale first-song artwork is
    /// never mistaken for a dedicated playlist cover after upgrading.
    public var hasDedicatedCoverArt: Bool
    public var folderBinding: PlaylistFolderBinding?
    /// 成员表本身保存用户排好的先后。旧歌单和从未手排过的歌单仍按文件夹顺序更新。
    public var usesManualFolderOrder = false
    /// 用户手动排定的位次,从 1 开始。0 表示"还没排过",这类歌单排在所有
    /// 排过序的前面,组内仍按最近更新在前 —— 新建或新同步进来的歌单因此出现
    /// 在最上面,而用户排好的顺序不会被一次更新打乱。见 `PlaylistManualOrderPolicy`。
    public var sortOrder: Int
    /// 置顶的歌(#412),最近置顶的在最前。存的是本机的歌曲 id,不改成员先后;
    /// 任何排序下这些歌都排在最上面,见 `PlaylistPinnedSongsPolicy`。
    /// 旧快照和旧版本推来的记录没有这一项,按没有置顶处理。
    // crash-pattern: allow song-id-collection-property explicit user-pinned song IDs at the top of a single playlist
    public var pinnedSongIDs: [String]

    public var allowsManualSongOrder: Bool {
        !isDeleted && !MirrorPlaylistIdentity.isMirrorPlaylist(id)
    }

    public var allowsManualSongMembership: Bool {
        folderBinding == nil && !MirrorPlaylistIdentity.isMirrorPlaylist(id)
    }
    /// Soft-delete flag. When true, the playlist is hidden from the regular UI
    /// but kept on disk + in CloudKit so other devices can converge before the
    /// 30-day prune sweeps it for good.
    public var isDeleted: Bool
    public var deletedAt: Date?
    /// Logical mutation version used for cross-device conflict resolution.
    /// Unlike `updatedAt`, this value is not affected by clock skew.
    public var syncRevision: Int64
    /// Stable installation identifier. It deterministically breaks ties when
    /// two offline devices advance the same logical revision.
    public var syncWriterID: String
    /// Unique, idempotent operation identifier for the latest mutation.
    public var syncOperationID: String
    /// Identity of the delete operation represented by this tombstone.
    public var deleteOperationID: String?
    /// An active record may supersede a tombstone only when it explicitly
    /// names the exact delete operation the user restored.
    public var restoredDeleteOperationID: String?
    /// Compacted tombstones no longer retain playlist membership, but remain
    /// syncable indefinitely so a long-offline device cannot resurrect them.
    public var isPurged: Bool

    public init(
        id: String = UUID().uuidString,
        name: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        coverArtPath: String? = nil,
        hasDedicatedCoverArt: Bool = false,
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        syncRevision: Int64 = 0,
        syncWriterID: String = "",
        syncOperationID: String = "",
        deleteOperationID: String? = nil,
        restoredDeleteOperationID: String? = nil,
        isPurged: Bool = false,
        folderBinding: PlaylistFolderBinding? = nil,
        sortOrder: Int = 0,
        descriptionText: String = "",
        pinnedSongIDs: [String] = []
    ) {
        self.id = id
        self.name = name
        self.descriptionText = descriptionText
        self.pinnedSongIDs = pinnedSongIDs
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.coverArtPath = coverArtPath
        self.hasDedicatedCoverArt = hasDedicatedCoverArt
        self.folderBinding = folderBinding
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.syncRevision = syncRevision
        self.syncWriterID = syncWriterID
        self.syncOperationID = syncOperationID
        self.deleteOperationID = deleteOperationID
        self.restoredDeleteOperationID = restoredDeleteOperationID
        self.isPurged = isPurged
        self.sortOrder = sortOrder
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.descriptionText = try c.decodeIfPresent(String.self, forKey: .descriptionText) ?? ""
        self.artistSelectionKey = try c.decodeIfPresent(String.self, forKey: .artistSelectionKey)
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
        self.updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        self.coverArtPath = try c.decodeIfPresent(String.self, forKey: .coverArtPath)
        self.hasDedicatedCoverArt = try c.decodeIfPresent(
            Bool.self,
            forKey: .hasDedicatedCoverArt
        ) ?? false
        self.folderBinding = try c.decodeIfPresent(PlaylistFolderBinding.self, forKey: .folderBinding)
        self.usesManualFolderOrder = try c.decodeIfPresent(Bool.self, forKey: .usesManualFolderOrder) ?? false
        self.isDeleted = try c.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
        self.deletedAt = try c.decodeIfPresent(Date.self, forKey: .deletedAt)
        self.syncRevision = try c.decodeIfPresent(Int64.self, forKey: .syncRevision) ?? 0
        self.syncWriterID = try c.decodeIfPresent(String.self, forKey: .syncWriterID) ?? ""
        self.syncOperationID = try c.decodeIfPresent(String.self, forKey: .syncOperationID) ?? ""
        self.deleteOperationID = try c.decodeIfPresent(String.self, forKey: .deleteOperationID)
        self.restoredDeleteOperationID = try c.decodeIfPresent(String.self, forKey: .restoredDeleteOperationID)
        self.isPurged = try c.decodeIfPresent(Bool.self, forKey: .isPurged) ?? false
        self.sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        self.pinnedSongIDs = try c.decodeIfPresent([String].self, forKey: .pinnedSongIDs) ?? []
    }
}

extension Playlist: FetchableRecord, PersistableRecord {
    public static var databaseTableName: String { "playlists" }
}

/// A platform-neutral artwork candidate for a playlist. The policy intentionally
/// describes *what* should be tried without claiming that a non-empty reference
/// is displayable. App targets still have to resolve the candidate through their
/// real cache, source connector, or MusicKit loader.
public struct PlaylistArtworkCandidate: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable {
        case dedicated
        case song
    }

    public let kind: Kind
    public let id: String
    public let songID: String?
    public let artworkReference: String?

    public init(
        kind: Kind,
        id: String,
        songID: String? = nil,
        artworkReference: String? = nil
    ) {
        self.kind = kind
        self.id = id
        self.songID = songID
        self.artworkReference = artworkReference
    }
}

public struct PlaylistArtworkResolutionPlan: Equatable, Sendable {
    /// Changes when the playlist ID, dedicated artwork, membership, or any
    /// member's artwork-loading identity changes. It is deterministic across
    /// launches and Apple platforms (unlike Swift's randomized `Hasher`).
    public let signature: String
    public let candidates: [PlaylistArtworkCandidate]

    public init(signature: String, candidates: [PlaylistArtworkCandidate]) {
        self.signature = signature
        self.candidates = candidates
    }
}

extension PlaylistArtworkResolutionPlan {
    /// 歌单页底色跟随封面时从哪一个候选取色(#425)。和封面同样按顺序挑:歌单自带的封面是本机文件才取得到色,
    /// 不是就跳过;歌曲候选先挑带封面引用的那首,都没有时用排第一的那首。
    public var tintCandidate: PlaylistArtworkCandidate? {
        var firstSong: PlaylistArtworkCandidate?
        for candidate in candidates {
            switch candidate.kind {
            case .dedicated:
                if let reference = candidate.artworkReference, Self.isLocalArtworkReference(reference) {
                    return candidate
                }
            case .song:
                guard candidate.songID != nil else { continue }
                if candidate.artworkReference != nil { return candidate }
                if firstSong == nil { firstSong = candidate }
            }
        }
        return firstSong
    }

    /// 封面引用是本机封面库里的文件名(不是路径、不是网址)。
    public static func isLocalArtworkReference(_ reference: String) -> Bool {
        !reference.isEmpty && !reference.contains("/") && !reference.contains("://")
    }
}

public struct PlaylistArtworkResolution<Value> {
    public let candidate: PlaylistArtworkCandidate
    public let value: Value

    public init(candidate: PlaylistArtworkCandidate, value: Value) {
        self.candidate = candidate
        self.value = value
    }
}

/// Shared ordering policy used by iPhone, iPad, macOS, and tvOS playlist art.
///
/// A dedicated playlist/source image is always attempted first. Song candidates
/// are then arranged with a stable pseudo-random rank derived from the playlist
/// ID and the complete member/artwork set. Input order therefore cannot silently
/// turn the first track into the cover, while membership or artwork changes are
/// allowed to produce a new deterministic choice.
public enum PlaylistArtworkResolutionPolicy {
    public static func makePlan(playlist: Playlist, songs: [Song]) -> PlaylistArtworkResolutionPlan {
        var seenSongIDs = Set<String>()
        let songCandidates = songs.compactMap { song -> PlaylistArtworkCandidate? in
            guard !song.id.isEmpty, seenSongIDs.insert(song.id).inserted else { return nil }
            let reference = cleaned(song.coverArtFileName)
            let identity = [
                "song",
                song.id,
                reference ?? "",
                song.sourceID,
                song.filePath,
                song.fileFormat.rawValue,
            ].joined(separator: "\u{1F}")
            return PlaylistArtworkCandidate(
                kind: .song,
                id: identity,
                songID: song.id,
                artworkReference: reference
            )
        }

        let dedicatedReference = playlist.hasDedicatedCoverArt
            ? cleaned(playlist.coverArtPath)
            : nil

        let memberSet = songCandidates.map(\.id).sorted()
        let seedMaterial = ([playlist.id, dedicatedReference ?? ""] + memberSet)
            .joined(separator: "\u{0}")
        // FNV-1a is incremental. Hash the shared member seed once, then extend
        // it with each candidate ID before sorting. The previous comparator
        // rebuilt and re-hashed the complete playlist twice for every
        // comparison, which made rendering a playlist cover grow roughly with
        // the square of its song count on the main actor.
        let candidateHashSeed = stableHash("\u{0}", startingAt: stableHash(seedMaterial))
        let rankedSongs = songCandidates
            .map { candidate in
                (candidate: candidate, rank: stableHash(candidate.id, startingAt: candidateHashSeed))
            }
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                return lhs.candidate.id < rhs.candidate.id
            }
            .map(\.candidate)

        var candidates: [PlaylistArtworkCandidate] = []
        if let dedicatedReference {
            candidates.append(PlaylistArtworkCandidate(
                kind: .dedicated,
                id: "dedicated\u{1F}\(dedicatedReference)",
                artworkReference: dedicatedReference
            ))
        }
        candidates.append(contentsOf: rankedSongs)

        let signatureMaterial = ([playlist.id] + candidates.map(\.id)).joined(separator: "\u{0}")
        let signature = String(stableHash(signatureMaterial), radix: 16)
        return PlaylistArtworkResolutionPlan(signature: signature, candidates: candidates)
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// FNV-1a has deliberately fixed constants and byte order, so its result is
    /// identical across processes and platforms. It is a selection hash, not a
    /// security primitive.
    private static func stableHash(
        _ value: String,
        startingAt initialHash: UInt64 = 14_695_981_039_346_656_037
    ) -> UInt64 {
        var hash = initialHash
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return hash
    }
}

/// Shared fallback runner. Each platform supplies its actual resource loader;
/// failed dedicated or song artwork automatically advances to the next stable
/// candidate instead of leaving a transparent result.
public enum PlaylistArtworkResolver {
    public static func resolve<Value>(
        plan: PlaylistArtworkResolutionPlan,
        isolation: isolated (any Actor)? = #isolation,
        using load: (PlaylistArtworkCandidate) async -> Value?
    ) async -> PlaylistArtworkResolution<Value>? {
        for candidate in plan.candidates {
            if Task.isCancelled { return nil }
            if let value = await load(candidate) {
                return PlaylistArtworkResolution(candidate: candidate, value: value)
            }
        }
        return nil
    }
}

public enum QuickAccessCoverStyle: String, CaseIterable, Sendable {
    case automatic, circle, square, collage

    public static let storageKey = "primuse.library.quickAccessCoverStyle.v1"
}

public enum QuickAccessArtworkPolicy {
    public static let collageTileCount = 4

    public static func usesCollage(
        style: QuickAccessCoverStyle,
        isSingleAlbum: Bool,
        hasManualArtworkOverride: Bool = false,
        artistAlbumCount: Int? = nil,
        songCount: Int? = nil
    ) -> Bool {
        guard style == .collage, !isSingleAlbum, !hasManualArtworkOverride else { return false }
        if let artistAlbumCount, artistAlbumCount == 1 { return false }
        if let songCount, songCount < collageTileCount { return false }
        return true
    }

    public static func displaysCollage<Value>(_ resolved: [Value]) -> Bool {
        resolved.count >= collageTileCount
    }

    public static func sampledIndices(count: Int, limit: Int) -> [Int] {
        guard count > 0, limit > 0 else { return [] }
        guard count > limit else { return Array(0..<count) }
        guard limit > 1 else { return [0] }
        let lastIndex = count - 1
        let intervals = limit - 1
        return (0..<limit).map { $0 * lastIndex / intervals }
    }

    public static func makePlan(itemID: String, songs: [Song]) -> PlaylistArtworkResolutionPlan {
        PlaylistArtworkResolutionPolicy.makePlan(
            playlist: Playlist(id: itemID, name: ""),
            songs: songs
        )
    }

    public static func candidateArtworkKey(_ candidate: PlaylistArtworkCandidate, song: Song) -> String {
        candidate.artworkReference.map { song.sourceID + "\u{0}" + $0 } ?? song.id
    }

    public static func hasPotentialCollage(
        plan: PlaylistArtworkResolutionPlan,
        songs: [Song]
    ) -> Bool {
        guard plan.candidates.count >= collageTileCount else { return false }
        let songsByID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var distinctKeys = Set<String>()
        distinctKeys.reserveCapacity(collageTileCount)
        for candidate in plan.candidates {
            guard let songID = candidate.songID, let song = songsByID[songID] else { continue }
            if distinctKeys.insert(candidateArtworkKey(candidate, song: song)).inserted,
               distinctKeys.count >= collageTileCount {
                return true
            }
        }
        return false
    }

    public static func resolveCollageEntries<Value>(
        plan: PlaylistArtworkResolutionPlan,
        songs: [Song],
        isolation: isolated (any Actor)? = #isolation,
        using load: (PlaylistArtworkCandidate) async -> Value?
    ) async -> [PlaylistArtworkResolution<Value>] {
        let songsByID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var resolvedKeys = Set<String>()
        var entries: [PlaylistArtworkResolution<Value>] = []
        var attempts = 0

        for candidate in plan.candidates {
            guard !Task.isCancelled, entries.count < collageTileCount, attempts < 24 else { break }
            guard let songID = candidate.songID, let song = songsByID[songID] else { continue }
            // Relative references belong to their source. Tracks without a
            // reference must still get a chance to resolve embedded artwork.
            let key = candidateArtworkKey(candidate, song: song)
            guard !resolvedKeys.contains(key) else { continue }
            attempts += 1
            if let value = await load(candidate) {
                guard !Task.isCancelled else { break }
                resolvedKeys.insert(key)
                entries.append(PlaylistArtworkResolution(candidate: candidate, value: value))
            }
        }
        return entries
    }

    public static func resolveCollage<Value>(
        plan: PlaylistArtworkResolutionPlan,
        songs: [Song],
        isolation: isolated (any Actor)? = #isolation,
        using load: (PlaylistArtworkCandidate) async -> Value?
    ) async -> [Value] {
        await resolveCollageEntries(plan: plan, songs: songs, using: load).map(\.value)
    }
}

public enum PlaylistConflictWinner: Sendable, Equatable {
    case local
    case remote
}

/// Pure state-machine policy shared by CloudKit and persistence tests.
public enum PlaylistReconciliationPolicy {
    /// 两份是不是同一次逻辑写入：删除 / 恢复 / 清除状态一致，版本完全相同。
    ///
    /// `winner` 对这种情况判给本地，以保证重复事件幂等；但本地「赢」不等于本地更新。
    /// 等价时不能再把本地推一遍 —— 两台设备都会这么判，同一条歌单就被互相保存不停
    /// （封面覆盖踩过同一个坑，见 `LibraryArtworkOverrideReconciliationPolicy.outcome`）。
    public static func isEquivalent(local: Playlist, remote: Playlist) -> Bool {
        guard local.id == remote.id,
              local.isDeleted == remote.isDeleted,
              local.isPurged == remote.isPurged else { return false }
        if !local.isDeleted,
           (local.restoredDeleteOperationID == nil) != (remote.restoredDeleteOperationID == nil) {
            return false
        }
        return compareVersion(local, remote) == .orderedSame
    }

    public static func winner(local: Playlist, remote: Playlist) -> PlaylistConflictWinner {
        precondition(local.id == remote.id)

        if local.isDeleted != remote.isDeleted {
            let deleted = local.isDeleted ? local : remote
            let active = local.isDeleted ? remote : local
            let isExplicitRestore = active.restoredDeleteOperationID != nil
                && active.restoredDeleteOperationID == deleted.deleteOperationID
                && compareVersion(active, deleted) == .orderedDescending
            if isExplicitRestore {
                return local.isDeleted ? .remote : .local
            }
            return local.isDeleted ? .local : .remote
        }

        if !local.isDeleted,
           (local.restoredDeleteOperationID == nil) != (remote.restoredDeleteOperationID == nil) {
            return local.restoredDeleteOperationID != nil ? .local : .remote
        }

        switch compareVersion(local, remote) {
        case .orderedAscending:
            return .remote
        case .orderedDescending:
            return .local
        case .orderedSame:
            if local.isPurged != remote.isPurged {
                return local.isPurged ? .local : .remote
            }
            return .local
        }
    }

    private static func compareVersion(_ lhs: Playlist, _ rhs: Playlist) -> ComparisonResult {
        if lhs.syncRevision != rhs.syncRevision {
            return lhs.syncRevision < rhs.syncRevision ? .orderedAscending : .orderedDescending
        }
        if lhs.syncWriterID != rhs.syncWriterID {
            return lhs.syncWriterID < rhs.syncWriterID ? .orderedAscending : .orderedDescending
        }
        if lhs.syncOperationID != rhs.syncOperationID {
            return lhs.syncOperationID < rhs.syncOperationID ? .orderedAscending : .orderedDescending
        }
        // Old snapshots have no logical version. Retain their historical
        // modified-at behavior only within that legacy cohort.
        if lhs.syncRevision == 0, lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt < rhs.updatedAt ? .orderedAscending : .orderedDescending
        }
        return .orderedSame
    }
}

/// Versioned envelope stored in CloudKit's existing `songIdentities` Data
/// field. Reusing the deployed field keeps production schemas compatible.
public struct PlaylistCloudSyncEnvelope: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var playlist: Playlist
    public var songIdentities: [SongIdentity]
    /// 只有「不喜欢」那张记录歌单带:成员标记时的元数据快照,按发出这份记录的设备上的歌曲 id 存
    /// (就是 `songIdentities` 里的 `songID`)。可选字段:旧记录没有它照常解码,旧版本读到它也只是忽略。
    public var memberSnapshots: [String: DislikedSongSnapshot]?
    /// 超大歌单(内联 `songIDs` 超过上限改走 CKAsset 时)保留完整曲目 id 顺序,供确认与冲突合并使用。
    // crash-pattern: allow song-id-collection-property 单条超大歌单 CKAsset 信封的瞬时序列化载荷，仅在单次上传或合并期间存活
    public var songIDs: [String]?

    public init(
        playlist: Playlist,
        songIdentities: [SongIdentity],
        memberSnapshots: [String: DislikedSongSnapshot]? = nil,
        songIDs: [String]? = nil
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.playlist = playlist
        self.songIdentities = songIdentities
        self.memberSnapshots = memberSnapshots
        self.songIDs = songIDs
    }
}

public enum PlaylistDescriptionPolicy {
    public static func supportsServerWriteback(_ type: MusicSourceType) -> Bool {
        switch type {
        case .subsonic, .navidrome, .airsonic, .gonic, .zspace, .jellyfin, .emby, .plex, .songloft: true
        default: false
        }
    }

    public static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
