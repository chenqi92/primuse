import Foundation

/// 本地歌单和一台音乐服务器上的歌单「保持同步」的关联(「同步歌单」面板里的「保持同步」)。
///
/// 关联打开以后,本地成员一变(防抖合批)、App 回到前台、启动完成时,都把本地成员经
/// `PlaylistEntryMatcher` 换成那台服务器上的歌,和服务端歌单此刻的成员比一次:缺的加上,
/// 「镜像」模式下多的删掉(`ServerPlaylistMirrorReconciliation`)。
///
/// 只存几个 id 和模式,不存歌:关联随设置的 iCloud 键值同步走(`PlaylistServerLinkDocument`),
/// 条数有上限。每台设备各自对齐,上次的结果记在这台设备上(`PlaylistServerLinkStatus`),不同步——
/// 几台设备轮流写同一个键,键值存储会被一次次没有实际改动的结果刷满。
public struct PlaylistServerLink: Codable, Hashable, Sendable, Identifiable {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        /// 服务端歌单和本地保持一致:缺的加上,服务器上另外加的歌删掉。
        case mirror
        /// 只往服务端歌单里加,不删。
        case appendOnly
    }

    public var playlistID: String
    public var sourceID: String
    public var serverPlaylistID: String
    /// 关联时服务端歌单的名字,面板里显示用。
    public var serverPlaylistName: String
    public var mode: Mode
    /// 服务端歌单是 Primuse 为这条关联新建的。
    public var createdByPrimuse: Bool
    /// 这条关联最后一次改动(建立、改模式、解除)的时间。几台设备各改了一份时取晚的。
    public var updatedAt: Date
    /// 解除关联留下的记录,同步给别的设备后才不会被它们那份旧的带回来。
    public var isRemoved: Bool

    public var id: String { Self.id(playlistID: playlistID, sourceID: sourceID, serverPlaylistID: serverPlaylistID) }

    public init(
        playlistID: String,
        sourceID: String,
        serverPlaylistID: String,
        serverPlaylistName: String,
        mode: Mode,
        createdByPrimuse: Bool,
        updatedAt: Date = Date(),
        isRemoved: Bool = false
    ) {
        self.playlistID = playlistID
        self.sourceID = sourceID
        self.serverPlaylistID = serverPlaylistID
        self.serverPlaylistName = serverPlaylistName
        self.mode = mode
        self.createdByPrimuse = createdByPrimuse
        self.updatedAt = updatedAt
        self.isRemoved = isRemoved
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        playlistID = try c.decode(String.self, forKey: .playlistID)
        sourceID = try c.decode(String.self, forKey: .sourceID)
        serverPlaylistID = try c.decode(String.self, forKey: .serverPlaylistID)
        serverPlaylistName = try c.decodeIfPresent(String.self, forKey: .serverPlaylistName) ?? ""
        // 以后再加的模式,这个版本不认识时按「只追加」——宁可不删。
        mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)) ?? .appendOnly
        createdByPrimuse = try c.decodeIfPresent(Bool.self, forKey: .createdByPrimuse) ?? false
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date(timeIntervalSince1970: 0)
        isRemoved = try c.decodeIfPresent(Bool.self, forKey: .isRemoved) ?? false
    }

    public static func id(playlistID: String, sourceID: String, serverPlaylistID: String) -> String {
        [playlistID, sourceID, serverPlaylistID].joined(separator: "\u{1F}")
    }
}

/// 一条关联在这台设备上最近一次对齐的结果。
public struct PlaylistServerLinkStatus: Codable, Hashable, Sendable {
    public var lastSyncedAt: Date?
    public var lastFailureAt: Date?
    /// 最近一次失败的原因(给人看的一句话);之后成功了就清掉。
    public var lastFailureReason: String?
    public var lastAddedCount: Int
    public var lastRemovedCount: Int

    public init(
        lastSyncedAt: Date? = nil,
        lastFailureAt: Date? = nil,
        lastFailureReason: String? = nil,
        lastAddedCount: Int = 0,
        lastRemovedCount: Int = 0
    ) {
        self.lastSyncedAt = lastSyncedAt
        self.lastFailureAt = lastFailureAt
        self.lastFailureReason = lastFailureReason
        self.lastAddedCount = lastAddedCount
        self.lastRemovedCount = lastRemovedCount
    }

    public var isFailing: Bool { lastFailureReason != nil }

    public func succeeded(at date: Date, added: Int, removed: Int) -> Self {
        Self(lastSyncedAt: date, lastAddedCount: added, lastRemovedCount: removed)
    }

    public func failed(at date: Date, reason: String) -> Self {
        var next = self
        next.lastFailureAt = date
        next.lastFailureReason = reason
        return next
    }
}

/// 存进键值存储的整份关联。按 id 取晚改的那份;解除的留一阵子记录再清掉。
public struct PlaylistServerLinkDocument: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    /// 同时开着的关联最多这么多条。
    public static let maximumActiveLinks = 32
    /// 连同解除留下的记录,整份最多这么多条。
    public static let maximumEntries = 64
    /// 解除留下的记录保留这么久。
    public static let removedRetention: TimeInterval = 30 * 24 * 3600

    public var version: Int
    public var links: [PlaylistServerLink]

    public init(links: [PlaylistServerLink] = []) {
        self.version = Self.currentVersion
        self.links = links
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        // 单条读不出(以后的格式)就跳过它,不让整份作废。
        links = (try c.decodeIfPresent([FailableLink].self, forKey: .links) ?? []).compactMap(\.link)
    }

    private struct FailableLink: Decodable {
        let link: PlaylistServerLink?
        init(from decoder: Decoder) throws { link = try? PlaylistServerLink(from: decoder) }
    }

    /// 开着的关联,按建立先后。
    public var activeLinks: [PlaylistServerLink] { links.filter { !$0.isRemoved } }

    public func activeLinks(forPlaylist playlistID: String) -> [PlaylistServerLink] {
        activeLinks.filter { $0.playlistID == playlistID }
    }

    public var canAddLink: Bool { activeLinks.count < Self.maximumActiveLinks }

    /// 建立(或改)一条关联。开着的已经满了、又不是改已有的那条时返回 nil。
    public func upserting(_ link: PlaylistServerLink) -> Self? {
        var next = self
        if let index = next.links.firstIndex(where: { $0.id == link.id }) {
            if next.links[index].isRemoved, !link.isRemoved, !canAddLink { return nil }
            next.links[index] = link
        } else {
            guard link.isRemoved || canAddLink else { return nil }
            next.links.append(link)
        }
        return next.pruned(now: link.updatedAt)
    }

    /// 解除:留一条记录,别的设备同步到之后也解除。
    public func removing(linkID: String, at date: Date) -> Self {
        var next = self
        guard let index = next.links.firstIndex(where: { $0.id == linkID }), !next.links[index].isRemoved else { return self }
        next.links[index].isRemoved = true
        next.links[index].updatedAt = date
        return next.pruned(now: date)
    }

    /// 两份合并:同一条取晚改的;一样晚时解除的那份赢(宁可少同步,不让解除了的又活过来)。
    public static func merged(_ lhs: Self, _ rhs: Self, now: Date = Date()) -> Self {
        var byID: [String: PlaylistServerLink] = [:]
        var order: [String] = []
        for link in lhs.links + rhs.links {
            if let existing = byID[link.id] {
                if link.updatedAt > existing.updatedAt
                    || (link.updatedAt == existing.updatedAt && link.isRemoved && !existing.isRemoved) {
                    byID[link.id] = link
                }
            } else {
                byID[link.id] = link
                order.append(link.id)
            }
        }
        return Self(links: order.compactMap { byID[$0] }).pruned(now: now)
    }

    /// 解除超过保留期的记录清掉;超出上限时先丢最早的解除记录,再丢最早改过的关联。
    public func pruned(now: Date) -> Self {
        var kept = links.filter { !$0.isRemoved || now.timeIntervalSince($0.updatedAt) < Self.removedRetention }
        while kept.count > Self.maximumEntries {
            let removed = kept.indices.filter { kept[$0].isRemoved }
            let candidates = removed.isEmpty ? Array(kept.indices) : removed
            guard let oldest = candidates.min(by: { kept[$0].updatedAt < kept[$1].updatedAt }) else { break }
            kept.remove(at: oldest)
        }
        return Self(links: kept)
    }

    public func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(self)
    }

    public static func decode(_ data: Data?) -> Self? {
        guard let data else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Self.self, from: data)
    }
}

/// 哪些歌单能「保持同步」、默认用哪种模式。
public enum PlaylistServerLinkPolicy {
    /// 普通的本地歌单和「不喜欢」可以;智能歌单、服务端镜像来的歌单、跟着文件夹走的歌单、「我喜欢」
    /// (它和服务端收藏双向同步)不行。`allowsManualSongMembership` 就是 `Playlist.allowsManualSongMembership`。
    public static func isEligible(
        playlistID: String,
        allowsManualSongMembership: Bool,
        likedPlaylistID: String,
        dislikedPlaylistID: String
    ) -> Bool {
        if playlistID == dislikedPlaylistID { return true }
        guard playlistID != likedPlaylistID, !MirrorPlaylistIdentity.isMirrorPlaylist(playlistID) else { return false }
        return allowsManualSongMembership
    }

    /// 刚关联时默认用哪种模式;nil 表示要先问用户。
    /// - 服务端歌单是这一次新建的:镜像(服务器不支持删歌时只能追加)。
    /// - 关联的是服务器上已有的歌单:要先确认「会删掉服务器上另外加的歌」,或者选「只追加」;
    ///   服务器不支持删歌时不用问,只追加。
    public static func defaultMode(createdNewPlaylist: Bool, supportsRemoving: Bool) -> PlaylistServerLink.Mode? {
        guard supportsRemoving else { return .appendOnly }
        return createdNewPlaylist ? .mirror : nil
    }

    /// 实际按哪种模式对齐:服务器不支持删歌时镜像退成只追加(界面上写明原因)。
    public static func effectiveMode(_ mode: PlaylistServerLink.Mode, supportsRemoving: Bool) -> PlaylistServerLink.Mode {
        supportsRemoving ? mode : .appendOnly
    }
}

/// 对齐一次要对服务端歌单做什么。只看歌曲 id,不碰网络,所以能在 Kit 里测。
public enum ServerPlaylistMirrorReconciliation {
    public struct Plan: Equatable, Sendable {
        /// 要加的服务器歌曲 id,按本地歌单的先后,没有重复。
        public var toAdd: [String]
        /// 要删的服务器歌曲 id,按服务端歌单的先后,没有重复。
        public var toRemove: [String]

        public init(toAdd: [String] = [], toRemove: [String] = []) {
            self.toAdd = toAdd
            self.toRemove = toRemove
        }

        public var isEmpty: Bool { toAdd.isEmpty && toRemove.isEmpty }
    }

    /// - Parameters:
    ///   - local: 本地成员里有把握对上的、换成这台服务器上的歌曲 id,按歌单先后(可能重复)。
    ///   - server: 对齐那一刻读到的服务端歌单成员;nil 表示读不到,这时什么也不做。
    ///   - mode: 镜像才删;只追加不删。
    ///   - localIsComplete: 本地成员这台设备看全了没有。还有别的设备同步来、这台设备还没对上的成员时,
    ///     不知道它们在服务器上对应哪首,这一轮只加不删。
    public static func plan(
        local: [String],
        server: [String]?,
        mode: PlaylistServerLink.Mode,
        localIsComplete: Bool = true
    ) -> Plan? {
        guard let server else { return nil }
        let serverSet = Set(server)
        var seen = Set<String>()
        let toAdd = local.filter { !$0.isEmpty && !serverSet.contains($0) && seen.insert($0).inserted }
        guard mode == .mirror, localIsComplete else { return Plan(toAdd: toAdd) }
        let localSet = Set(local)
        var removed = Set<String>()
        let toRemove = server.filter { !localSet.contains($0) && removed.insert($0).inserted }
        return Plan(toAdd: toAdd, toRemove: toRemove)
    }
}
