import Foundation

/// 经 iCloud 键值存储同步的那一份订阅定义。只有用户的决定(订了哪些、每档的设置、
/// 已播水位线、文件夹与标签),不含刷新状态 —— 别的设备的 ETag 同步过来会让这台拿到 304 却一集都没有。
public struct PodcastSubscriptionRecord: Codable, Hashable, Sendable {
    public var id: String
    public var feedURL: URL
    public var title: String
    public var author: String?
    public var artworkURL: URL?
    public var directoryID: Int?
    public var subscribedAt: Date
    public var settings: PodcastShowSettings
    public var playedThrough: Date?
    public var reopenedEpisodeIDs: [String]
    /// 上次打开节目页的时间:一台设备上看过的新单集,另一台的角标也跟着清。
    public var newEpisodesSeenAt: Date?
    /// 文件夹与标签。新版本总是写上这两个键:没有文件夹写空串、没有标签写空数组,
    /// 这样「清掉了」也能传到别的设备。解出来是 nil 说明记录出自不认识它们的旧版本
    /// (旧版本重新推送时会把键丢掉),这时 `apply(to:)` 不动本机的文件夹和标签。
    public var folderName: String?
    public var tagNames: [String]?
    public var modifiedAt: Date

    public init(show: PodcastShow) {
        id = show.id
        feedURL = show.feedURL
        title = show.title
        author = show.author
        artworkURL = show.artworkURL
        directoryID = show.directoryID
        subscribedAt = show.subscribedAt
        settings = show.settings
        playedThrough = show.playedThrough
        reopenedEpisodeIDs = show.reopenedEpisodeIDs.sorted()
        newEpisodesSeenAt = show.newEpisodesSeenAt
        folderName = show.assignedFolderName ?? ""
        tagNames = show.assignedTagNames
        modifiedAt = show.definitionModifiedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, feedURL, title, author, artworkURL, directoryID, subscribedAt, settings
        case playedThrough, reopenedEpisodeIDs, newEpisodesSeenAt, folderName, tagNames, modifiedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        feedURL = try c.decode(URL.self, forKey: .feedURL)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        author = try c.decodeIfPresent(String.self, forKey: .author)
        artworkURL = try c.decodeIfPresent(URL.self, forKey: .artworkURL)
        directoryID = try c.decodeIfPresent(Int.self, forKey: .directoryID)
        subscribedAt = try c.decodeIfPresent(Date.self, forKey: .subscribedAt) ?? .distantPast
        settings = try c.decodeIfPresent(PodcastShowSettings.self, forKey: .settings) ?? PodcastShowSettings()
        playedThrough = try c.decodeIfPresent(Date.self, forKey: .playedThrough)
        reopenedEpisodeIDs = try c.decodeIfPresent([String].self, forKey: .reopenedEpisodeIDs) ?? []
        newEpisodesSeenAt = try c.decodeIfPresent(Date.self, forKey: .newEpisodesSeenAt)
        folderName = try c.decodeIfPresent(String.self, forKey: .folderName)
        tagNames = try c.decodeIfPresent([String].self, forKey: .tagNames)
        modifiedAt = try c.decodeIfPresent(Date.self, forKey: .modifiedAt) ?? subscribedAt
    }

    /// 别的设备订的、本机还没取过 feed 的节目:先用记录里的名字和封面占位,刷新后补全。
    public func makeShow() -> PodcastShow {
        PodcastShow(
            id: id,
            feedURL: feedURL,
            title: title,
            author: author,
            artworkURL: artworkURL,
            directoryID: directoryID,
            subscribedAt: subscribedAt,
            settings: settings,
            playedThrough: playedThrough,
            reopenedEpisodeIDs: Set(reopenedEpisodeIDs),
            newEpisodesSeenAt: newEpisodesSeenAt,
            definitionModifiedAt: modifiedAt,
            folderName: RadioStationOrganization.normalizedFolderName(folderName),
            tagNames: RadioStationOrganization.normalizedTagNames(tagNames)
        )
    }

    /// 把记录里的用户决定写到已有的节目上,节目自己的信息和刷新状态不动。
    public func apply(to show: inout PodcastShow) {
        if show.feedURL != feedURL {
            show.feedURL = feedURL
            show.httpETag = nil
            show.httpLastModified = nil
        }
        show.settings = settings
        show.playedThrough = playedThrough
        show.reopenedEpisodeIDs = Set(reopenedEpisodeIDs)
        // 旧版本推上来的记录没有这一项:看过的时间只往后走,不被它抹掉。
        if let newEpisodesSeenAt, newEpisodesSeenAt > (show.newEpisodesSeenAt ?? .distantPast) {
            show.newEpisodesSeenAt = newEpisodesSeenAt
        }
        if let folderName { show.folderName = RadioStationOrganization.normalizedFolderName(folderName) }
        if let tagNames { show.tagNames = RadioStationOrganization.normalizedTagNames(tagNames) }
        show.definitionModifiedAt = modifiedAt
        if show.directoryID == nil { show.directoryID = directoryID }
    }

    /// 两边是同一版定义(修改时间相同)时,文件夹与标签只会是在旧版本手里丢的:本机升级前就收到过
    /// 这一版,或者云端这份被旧版本重新推过一遍。本机这边丢了就照记录补上(不算一次改动);
    /// 云端那份丢了、本机还有,返回 true,让本机把完整的推回去。
    func restoreOrganization(into show: inout PodcastShow) -> Bool {
        let localIsEmpty = show.assignedFolderName == nil && show.assignedTagNames.isEmpty
        guard folderName != nil || tagNames != nil else { return !localIsEmpty }
        if localIsEmpty {
            if let folderName { show.folderName = RadioStationOrganization.normalizedFolderName(folderName) }
            if let tagNames { show.tagNames = RadioStationOrganization.normalizedTagNames(tagNames) }
        }
        return false
    }
}

public struct PodcastSubscriptionDocument: Codable, Hashable, Sendable {
    public var subscriptions: [PodcastSubscriptionRecord]
    /// 退订过的节目 id → 退订时间。另一台设备还没收到退订时,靠它判断谁更新。
    public var removed: [String: Date]

    public init(subscriptions: [PodcastSubscriptionRecord] = [], removed: [String: Date] = [:]) {
        self.subscriptions = subscriptions
        self.removed = removed
    }

    private enum CodingKeys: String, CodingKey { case subscriptions, removed }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subscriptions = try c.decodeIfPresent([PodcastSubscriptionRecord].self, forKey: .subscriptions) ?? []
        removed = try c.decodeIfPresent([String: Date].self, forKey: .removed) ?? [:]
    }

    public static func decode(_ raw: String?) -> PodcastSubscriptionDocument? {
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8) else { return nil }
        return try? Self.decoder.decode(PodcastSubscriptionDocument.self, from: data)
    }

    internal func encodedData() -> Data? {
        try? Self.encoder.encode(self)
    }

    public func encoded() -> String {
        guard let data = encodedData() else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        // 两台设备合出同一份内容时编码也要一字不差,键值存储才认得出「没变」。
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()
}

public enum PodcastSubscriptionSync {
    /// 退订记录留多久。超过这么久还没同步到的设备,再订回来也不算冲突。
    public static let tombstoneLifetime: TimeInterval = 180 * 24 * 3600

    public static func document(shows: [PodcastShow], removed: [String: Date], now: Date) -> PodcastSubscriptionDocument {
        let live = Set(shows.map(\.id))
        let tombstones = removed.filter { !live.contains($0.key) && now.timeIntervalSince($0.value) < tombstoneLifetime }
        return PodcastSubscriptionDocument(
            subscriptions: shows.map(PodcastSubscriptionRecord.init(show:)).sorted { $0.id < $1.id },
            removed: tombstones
        )
    }

    public struct Outcome: Sendable, Hashable {
        /// 合并后本机应有的节目(保持本机原有顺序,新来的接在后面)。
        public var shows: [PodcastShow]
        public var removed: [String: Date]
        /// 别的设备新订的:本机还没有单集,要去取 feed。
        public var addedShowIDs: [String]
        /// 别的设备退订的。
        public var removedShowIDs: [String]
        /// 本机有云端没有的改动(新订阅、更新的设置):合并结果要推回去。
        public var needsPush: Bool
    }

    /// 云端那份和本机合并。每档节目按「订阅/改设置的时间」与「退订时间」谁新谁算。
    public static func merge(
        local shows: [PodcastShow],
        localRemoved: [String: Date],
        remote: PodcastSubscriptionDocument,
        now: Date
    ) -> Outcome {
        var removed = localRemoved
        for (id, date) in remote.removed where (removed[id] ?? .distantPast) < date {
            removed[id] = date
        }
        let remoteByID = Dictionary(remote.subscriptions.map { ($0.id, $0) }, uniquingKeysWith: { lhs, rhs in
            lhs.modifiedAt.timeIntervalSinceReferenceDate >= rhs.modifiedAt.timeIntervalSinceReferenceDate ? lhs : rhs
        })

        var result: [PodcastShow] = []
        var removedIDs: [String] = []
        var needsPush = false
        var seen = Set<String>()

        for var show in shows {
            seen.insert(show.id)
            if let record = remoteByID[show.id] {
                if record.modifiedAt > show.definitionModifiedAt {
                    record.apply(to: &show)
                } else if record.modifiedAt < show.definitionModifiedAt {
                    needsPush = true
                } else if record.restoreOrganization(into: &show) {
                    needsPush = true
                }
                // 时间相同时不比节目名和封面:那是各自刷新 feed 得来的,两台设备一时不一致很正常,
                // 拿它判断「要推」会让两边轮流把自己的版本推上去。
                result.append(show)
            } else if let removedAt = removed[show.id], removedAt.timeIntervalSinceReferenceDate >= show.definitionModifiedAt.timeIntervalSinceReferenceDate {
                removedIDs.append(show.id)
            } else {
                // 本机订了、云端还没有。
                needsPush = true
                result.append(show)
            }
        }

        var added: [String] = []
        for record in remote.subscriptions.sorted(by: { $0.subscribedAt < $1.subscribedAt }) where !seen.contains(record.id) {
            seen.insert(record.id)
            if let removedAt = removed[record.id], removedAt.timeIntervalSinceReferenceDate >= record.modifiedAt.timeIntervalSinceReferenceDate {
                // 本机后来退订了,云端那条是旧的。
                needsPush = true
                continue
            }
            result.append(record.makeShow())
            added.append(record.id)
        }

        let live = Set(result.map(\.id))
        removed = removed.filter { !live.contains($0.key) && now.timeIntervalSince($0.value) < tombstoneLifetime }
        if removed != remote.removed.filter({ !live.contains($0.key) && now.timeIntervalSince($0.value) < tombstoneLifetime }) {
            needsPush = true
        }
        return Outcome(shows: result, removed: removed, addedShowIDs: added, removedShowIDs: removedIDs, needsPush: needsPush)
    }
}

// MARK: - Liked episodes

/// 喜欢的单集。和「我喜欢」歌单分开记:单集不在曲库里,也不该推到音乐服务端的收藏。
/// 本机留一份单集与节目的快照,feed 不再列这一集、退订了这档节目,喜欢过的照样找得到、放得了。
public struct PodcastLikedEpisode: Codable, Hashable, Sendable {
    public var episode: PodcastEpisode
    public var showTitle: String
    public var showArtworkURL: URL?
    public var likedAt: Date

    public init(episode: PodcastEpisode, showTitle: String, showArtworkURL: URL?, likedAt: Date) {
        self.episode = episode
        self.showTitle = showTitle
        self.showArtworkURL = showArtworkURL
        self.likedAt = likedAt
    }
}

/// 经 iCloud 键值存储同步的那一份:只有单集 id 与时间。单集 id 由节目和 guid 算出来,
/// 每台设备都一样;单集内容各自从 feed 取。
public struct PodcastLikeDocument: Codable, Hashable, Sendable {
    /// 单集 id → 喜欢的时间。
    public var liked: [String: Date]
    /// 单集 id → 取消喜欢的时间。另一台设备还没收到取消时,靠它判断谁更新。
    public var unliked: [String: Date]

    public init(liked: [String: Date] = [:], unliked: [String: Date] = [:]) {
        self.liked = liked
        self.unliked = unliked
    }

    private enum CodingKeys: String, CodingKey { case liked, unliked }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        liked = try c.decodeIfPresent([String: Date].self, forKey: .liked) ?? [:]
        unliked = try c.decodeIfPresent([String: Date].self, forKey: .unliked) ?? [:]
    }

    public func isLiked(_ episodeID: String) -> Bool {
        liked[episodeID] != nil
    }

    /// 喜欢或取消。时间不比已记的新就不动(两台设备的时钟各走各的,以后到的为准)。
    @discardableResult
    public mutating func set(_ isLiked: Bool, episodeID: String, at date: Date) -> Bool {
        let latest = max(liked[episodeID] ?? .distantPast, unliked[episodeID] ?? .distantPast)
        guard date.timeIntervalSinceReferenceDate >= latest.timeIntervalSinceReferenceDate, isLiked != self.isLiked(episodeID) else { return false }
        if isLiked {
            liked[episodeID] = date
            unliked.removeValue(forKey: episodeID)
        } else {
            unliked[episodeID] = date
            liked.removeValue(forKey: episodeID)
        }
        return true
    }

    public static func decode(_ raw: String?) -> PodcastLikeDocument? {
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8) else { return nil }
        return try? Self.decoder.decode(PodcastLikeDocument.self, from: data)
    }

    internal func encodedData() -> Data? {
        try? Self.encoder.encode(self)
    }

    public func encoded() -> String {
        guard let data = encodedData() else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()
}

public enum PodcastLikeSync {
    /// 取消喜欢的记录留多久。过了这么久还没同步到的设备,只当那一集没被取消过。
    public static let tombstoneLifetime: TimeInterval = 180 * 24 * 3600
    /// 本机最多留这么多喜欢的单集; 键值存储上传时另按 `uploadByteBudget` 裁剪副本, 不动本机。
    public static let maximumLiked = 5_000
    /// 键值存储所有键加起来上限 1 MB; 这一份上传时超过预算只裁上传副本的最旧记录, 本机全留。
    public static let uploadByteBudget = 96 * 1024

    public struct Outcome: Equatable, Sendable {
        public var document: PodcastLikeDocument
        /// 上传副本里有云端没有的改动,要推回去。
        public var needsPush: Bool
    }

    /// 逐集按时间合:同一集两边都有记录时,时间新的那一边说了算;取消的记录过期就丢。
    public static func merge(
        local: PodcastLikeDocument,
        remote: PodcastLikeDocument,
        now: Date,
        uploadByteBudget: Int = uploadByteBudget
    ) -> Outcome {
        var merged = PodcastLikeDocument()
        let ids = Set(local.liked.keys).union(local.unliked.keys).union(remote.liked.keys).union(remote.unliked.keys)
        for id in ids {
            let likedAt = max(local.liked[id] ?? .distantPast, remote.liked[id] ?? .distantPast)
            let unlikedAt = max(local.unliked[id] ?? .distantPast, remote.unliked[id] ?? .distantPast)
            if likedAt > unlikedAt {
                merged.liked[id] = likedAt
            } else if unlikedAt > .distantPast, now.timeIntervalSince(unlikedAt) < tombstoneLifetime {
                merged.unliked[id] = unlikedAt
            }
        }
        if merged.liked.count > maximumLiked {
            let kept = merged.liked.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .prefix(maximumLiked)
            merged.liked = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        let upload = uploadDocument(merged, byteBudget: uploadByteBudget)
        return Outcome(document: merged, needsPush: brings(upload, to: remote))
    }

    /// 上传副本能不能给云端添上它没有的。超出额度时两台设备裁掉的旧记录不完全一样,
    /// 只要不同就推的话,它们会一直互相覆盖。
    static func brings(_ upload: PodcastLikeDocument, to remote: PodcastLikeDocument) -> Bool {
        func isNews(_ time: Date, _ id: String) -> Bool {
            let known = max(remote.liked[id] ?? .distantPast, remote.unliked[id] ?? .distantPast)
            return time.timeIntervalSinceReferenceDate > known.timeIntervalSinceReferenceDate
        }
        return upload.liked.contains { isNews($0.value, $0.key) } || upload.unliked.contains { isNews($0.value, $0.key) }
    }

    /// 上传到键值存储的那一份副本:放得下就全传,放不下先裁最旧的取消记录,再裁最旧的喜欢记录,
    /// 始终保留最新的条目且绝不改动本机的 `document`。结果确定、幂等。
    public static func uploadDocument(
        _ document: PodcastLikeDocument,
        byteBudget: Int = uploadByteBudget
    ) -> PodcastLikeDocument {
        guard byteBudget > 0 else { return PodcastLikeDocument() }
        if (document.encodedData()?.count ?? 0) <= byteBudget { return document }
        let unlikedSorted: [(String, Date)] = document.unliked
            .sorted { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }
            .map { ($0.key, $0.value) }
        let likedSorted: [(String, Date)] = document.liked
            .sorted { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }
            .map { ($0.key, $0.value) }
        let unlikedCount = unlikedSorted.count
        let totalCount = unlikedCount + likedSorted.count
        func trimmed(dropping count: Int) -> PodcastLikeDocument {
            if count <= unlikedCount {
                return PodcastLikeDocument(
                    liked: document.liked,
                    unliked: Dictionary(uniqueKeysWithValues: unlikedSorted.dropFirst(count))
                )
            }
            let likedDrop = count - unlikedCount
            return PodcastLikeDocument(
                liked: Dictionary(uniqueKeysWithValues: likedSorted.dropFirst(likedDrop)),
                unliked: [:]
            )
        }
        var low = 1
        var high = totalCount
        var best = PodcastLikeDocument()
        while low <= high {
            let mid = low + (high - low) / 2
            let candidate = trimmed(dropping: mid)
            if (candidate.encodedData()?.count ?? 0) <= byteBudget {
                best = candidate
                high = mid - 1
            } else {
                low = mid + 1
            }
        }
        return best
    }
}
