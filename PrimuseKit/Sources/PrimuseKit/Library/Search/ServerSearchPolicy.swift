import CryptoKit
import Foundation

/// 媒体服务器实时搜索的偏好键。支持在源设置中按单个源独立开启或关闭，也兼容全局开关。
public enum ServerSearchFeatureSettings {
    public static let enabledKey = "primuse.search.serverSearchEnabled.v1"
    /// 按源编码的覆盖表（每行 `<sourceID>=1` 或 `<sourceID>=0`），供 `@AppStorage` 响应式监听。
    public static let sourceOverridesKey = "primuse.search.serverSearchSourceOverrides.v1"

    public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    public static var isEnabled: Bool {
        isEnabled(defaults: .standard)
    }

    public static func decodeOverrides(_ rawValue: String) -> [String: Bool] {
        guard !rawValue.isEmpty else { return [:] }
        var map: [String: Bool] = [:]
        for line in rawValue.split(separator: "\n") {
            guard let eq = line.lastIndex(of: "=") else { continue }
            let id = String(line[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
            let flag = line[line.index(after: eq)...]
            guard !id.isEmpty else { continue }
            if flag == "1" {
                map[id] = true
            } else if flag == "0" {
                map[id] = false
            }
        }
        return map
    }

    public static func encodeOverrides(_ overrides: [String: Bool]) -> String {
        overrides
            .filter { !$0.key.isEmpty }
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value ? "1" : "0")" }
            .joined(separator: "\n")
    }

    public static func hasAnyExplicitlyEnabledSource(in rawValue: String) -> Bool {
        decodeOverrides(rawValue).values.contains(true)
    }

    public static func clearedExplicitlyEnabledSources(in rawValue: String) -> String {
        let updated = decodeOverrides(rawValue).filter { !$0.value }
        return encodeOverrides(updated)
    }

    public static func clearedExplicitlyDisabledSources(in rawValue: String) -> String {
        let updated = decodeOverrides(rawValue).filter(\.value)
        return encodeOverrides(updated)
    }

    /// 用户是否主动关闭过服务器在线搜索（全局开关显式设为 false，或任一源显式设为 0）。
    /// 未曾改动过开关的新环境返回 false，以便搜索页直接展示一键开启入口。
    public static func hasExplicitDisableDecision(
        defaults: UserDefaults = .standard,
        overridesRawValue: String
    ) -> Bool {
        if let stored = defaults.object(forKey: enabledKey) as? Bool, !stored {
            return true
        }
        return decodeOverrides(overridesRawValue).values.contains(false)
    }

    /// 搜索页点「开启服务器在线搜索」时，连同此前在单源上显式关掉(`=0`)的覆盖项一并清掉，
    /// 确保点按后至少所有已启用的可搜索服务器立即生效。
    public static func enablingAllSearchableSources(
        for sources: [MusicSource],
        in rawValue: String
    ) -> String {
        guard !rawValue.isEmpty else { return "" }
        let searchableIDs = Set(
            sources
                .filter { $0.isEnabled && ServerSearchAvailabilityPolicy.supportsServerSearch($0.type) }
                .map(\.id)
        )
        let updated = decodeOverrides(rawValue).filter { key, isEnabled in
            isEnabled || !searchableIDs.contains(key)
        }
        return encodeOverrides(updated)
    }

    public static func isSourceEnabled(
        sourceID: String,
        globalEnabled: Bool,
        overridesRawValue: String
    ) -> Bool {
        if let explicit = decodeOverrides(overridesRawValue)[sourceID] {
            return explicit
        }
        return globalEnabled
    }

    public static func isSourceEnabled(
        sourceID: String,
        defaults: UserDefaults = .standard
    ) -> Bool {
        isSourceEnabled(
            sourceID: sourceID,
            globalEnabled: isEnabled(defaults: defaults),
            overridesRawValue: defaults.string(forKey: sourceOverridesKey) ?? ""
        )
    }

    public static func updatedOverrides(
        setting enabled: Bool,
        for sourceID: String,
        in rawValue: String
    ) -> String {
        guard !sourceID.isEmpty else { return rawValue }
        var map = decodeOverrides(rawValue)
        map[sourceID] = enabled
        return encodeOverrides(map)
    }

    public static func setSourceEnabled(
        _ enabled: Bool,
        for sourceID: String,
        defaults: UserDefaults = .standard
    ) {
        let current = defaults.string(forKey: sourceOverridesKey) ?? ""
        let next = updatedOverrides(setting: enabled, for: sourceID, in: current)
        defaults.set(next, forKey: sourceOverridesKey)
    }

    public static func removePreferences(
        for sourceID: String,
        defaults: UserDefaults = .standard
    ) {
        let current = defaults.string(forKey: sourceOverridesKey) ?? ""
        var map = decodeOverrides(current)
        guard map.removeValue(forKey: sourceID) != nil else { return }
        defaults.set(encodeOverrides(map), forKey: sourceOverridesKey)
    }
}

/// 媒体服务器实时搜索的可用性与节流策略。
///
/// 仅对用户已添加且启用的自托管音乐服务发起标准曲库搜索，不内置任何第三方音源或插件。
public enum ServerSearchAvailabilityPolicy {
    public static let debounce: Duration = .milliseconds(400)
    public static let perSourceLimit = 25
    public static let perSourceAlbumLimit = 8
    public static let perSourceTimeout: Duration = .seconds(15)

    public static func supportsServerSearch(_ type: MusicSourceType) -> Bool {
        switch type {
        case .subsonic, .navidrome, .airsonic, .gonic, .zspace,
             .songloft,
             .jellyfin, .emby, .plex,
             .synologyAudioStation,
             .fnMusic,
             .daoliyu:
            return true
        default:
            return false
        }
    }

    public static func searchableSources(
        in sources: [MusicSource],
        disabledSourceIDs: Set<String> = []
    ) -> [MusicSource] {
        sources.filter { source in
            source.isEnabled
                && !disabledSourceIDs.contains(source.id)
                && supportsServerSearch(source.type)
        }
    }

    public static func activeSearchableSources(
        in sources: [MusicSource],
        featureEnabled: Bool,
        sourceOverridesRawValue: String = "",
        disabledSourceIDs: Set<String> = []
    ) -> [MusicSource] {
        let overrides = ServerSearchFeatureSettings.decodeOverrides(sourceOverridesRawValue)
        return searchableSources(in: sources, disabledSourceIDs: disabledSourceIDs).filter { source in
            if let explicit = overrides[source.id] {
                return explicit
            }
            return featureEnabled
        }
    }

    public static func activeSearchableSources(
        in sources: [MusicSource],
        defaults: UserDefaults = .standard,
        disabledSourceIDs: Set<String> = []
    ) -> [MusicSource] {
        activeSearchableSources(
            in: sources,
            featureEnabled: ServerSearchFeatureSettings.isEnabled(defaults: defaults),
            sourceOverridesRawValue: defaults.string(forKey: ServerSearchFeatureSettings.sourceOverridesKey) ?? "",
            disabledSourceIDs: disabledSourceIDs
        )
    }

    public static func hasSearchableSource(
        in sources: [MusicSource],
        disabledSourceIDs: Set<String> = []
    ) -> Bool {
        !searchableSources(in: sources, disabledSourceIDs: disabledSourceIDs).isEmpty
    }

    public static func isEnabled(
        featureEnabled: Bool,
        sourceOverridesRawValue: String = "",
        sources: [MusicSource],
        disabledSourceIDs: Set<String> = []
    ) -> Bool {
        !activeSearchableSources(
            in: sources,
            featureEnabled: featureEnabled,
            sourceOverridesRawValue: sourceOverridesRawValue,
            disabledSourceIDs: disabledSourceIDs
        ).isEmpty
    }

    public static func normalizedQuery(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// 来自媒体服务器实时搜索的一首未入库候选曲目。
public struct ServerSearchHit: Identifiable, Hashable, Sendable {
    public let song: Song
    public let sourceName: String
    public let sourceType: MusicSourceType
    /// 服务器随这次回答说这首喜欢了没有。nil 是没说（这种服务器的搜索不带这个标记），不等于没喜欢。
    public let isLikedOnServer: Bool?

    public var id: String { song.id }

    public init(song: Song, sourceName: String, sourceType: MusicSourceType, isLikedOnServer: Bool? = nil) {
        self.song = song
        self.sourceName = sourceName
        self.sourceType = sourceType
        self.isLikedOnServer = isLikedOnServer
    }

    public static func == (lhs: ServerSearchHit, rhs: ServerSearchHit) -> Bool {
        lhs.song.id == rhs.song.id
            && lhs.song.sourceID == rhs.song.sourceID
            && lhs.song.filePath == rhs.song.filePath
            && lhs.song.title == rhs.song.title
            && lhs.sourceName == rhs.sourceName
            && lhs.sourceType == rhs.sourceType
            && lhs.isLikedOnServer == rhs.isLikedOnServer
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(song.id)
        hasher.combine(song.sourceID)
        hasher.combine(song.filePath)
    }
}

/// 来自媒体服务器实时搜索的一张未入库候选专辑。
public struct ServerSearchAlbumHit: Identifiable, Hashable, Sendable {
    public let albumID: String
    public let title: String
    public let artistName: String?
    public let year: Int?
    public let songCount: Int?
    public let coverArtReference: String?
    public let sourceID: String
    public let sourceName: String
    public let sourceType: MusicSourceType

    public var id: String { "\(sourceID):\(albumID)" }

    public init(
        albumID: String,
        title: String,
        artistName: String? = nil,
        year: Int? = nil,
        songCount: Int? = nil,
        coverArtReference: String? = nil,
        sourceID: String,
        sourceName: String,
        sourceType: MusicSourceType
    ) {
        self.albumID = albumID
        self.title = title
        self.artistName = artistName
        self.year = year
        self.songCount = songCount
        self.coverArtReference = coverArtReference
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.sourceType = sourceType
    }
}

/// 将媒体服务器实时返回的曲目与专辑与本机资料库去重，只保留尚未入库的条目并去除跨源/重复项。
public enum ServerSearchResultDeduplicator {
    /// 虚拟服务端条目路径（`/items/<id>.<ext>`、`/songs/<id>.<ext>`、`/songloft/songs/<id>.<ext>`）在完整扫描
    /// 与轻量搜索提示（如 Emby `/Search/Hints` 或 OpenSubsonic 转码后缀）之间可能携带不同音频扩展名。
    /// 剥离末尾已知音频扩展名后比较，确保同一服务端曲目不会因 `.flac` 与 `.mp3` 后缀差异重复出现。
    public static func canonicalServerItemPath(_ filePath: String) -> String {
        guard filePath.hasPrefix("/items/")
            || filePath.hasPrefix("/songs/")
            || filePath.hasPrefix("/songloft/songs/") else {
            return filePath
        }
        guard let dot = filePath.lastIndex(of: "."),
              let slash = filePath.lastIndex(of: "/"),
              dot > filePath.index(after: slash) else {
            return filePath
        }
        let ext = String(filePath[filePath.index(after: dot)...])
        guard AudioFormat.from(fileExtension: ext) != nil else {
            return filePath
        }
        return String(filePath[..<dot])
    }

    public static func sourcePathKey(sourceID: String, filePath: String) -> String {
        "\(sourceID)\0\(canonicalServerItemPath(filePath))"
    }

    /// 针对 `/items/<id>.<ext>` 与 `/songs/<id>.<ext>` 虚拟路径，生成常见音频容器后缀对应的确定性曲目主键，
    /// 以便仅靠 O(1) 主键查询 (`visibleSong(id:)`) 完成跨后缀去重，绝不在大曲库上触发全表扫描。
    public static func alternateServerSongIDs(for song: Song) -> [String] {
        let base = canonicalServerItemPath(song.filePath)
        guard base != song.filePath else { return [] }
        let extensions = ["flac", "mp3", "m4a", "wav", "ogg", "opus", "aac", "ape", "wv", "dsf", "dff", "alac"]
        var result: [String] = []
        result.reserveCapacity(extensions.count)
        for ext in extensions {
            let candidatePath = "\(base).\(ext)"
            guard candidatePath != song.filePath else { continue }
            let id = SHA256.hash(data: Data("\(song.sourceID):\(candidatePath)".utf8))
                .prefix(16)
                .map { String(format: "%02x", $0) }
                .joined()
            result.append(id)
        }
        return result
    }

    public static func sourceAlbumKey(sourceID: String, albumID: String) -> String {
        "\(sourceID)\0\(albumID)"
    }

    public static func normalizedAlbumTitleArtistKey(title: String, artistName: String?) -> String? {
        let normalizedTitle = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        guard !normalizedTitle.isEmpty else { return nil }
        let normalizedArtist = (artistName ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        return "\(normalizedTitle)\0\(normalizedArtist)"
    }

    public static func filterUnindexed(
        _ hits: [ServerSearchHit],
        localSongIDs: Set<String>,
        localSourceFilePaths: Set<String>
    ) -> [ServerSearchHit] {
        var seenIDs = localSongIDs
        var seenSourcePaths = localSourceFilePaths
        var result: [ServerSearchHit] = []
        result.reserveCapacity(hits.count)

        for hit in hits {
            let pathKey = sourcePathKey(sourceID: hit.song.sourceID, filePath: hit.song.filePath)
            guard !seenIDs.contains(hit.song.id),
                  !seenSourcePaths.contains(pathKey) else {
                continue
            }
            seenIDs.insert(hit.song.id)
            seenSourcePaths.insert(pathKey)
            result.append(hit)
        }
        return result
    }

    public static func filterUnindexedAlbums(
        _ hits: [ServerSearchAlbumHit],
        localSourceAlbumKeys: Set<String>,
        localTitleArtistKeys: Set<String> = []
    ) -> [ServerSearchAlbumHit] {
        var seenSourceAlbums = localSourceAlbumKeys
        var seenTitleArtists = localTitleArtistKeys
        var result: [ServerSearchAlbumHit] = []
        result.reserveCapacity(hits.count)

        for hit in hits {
            let sourceKey = sourceAlbumKey(sourceID: hit.sourceID, albumID: hit.albumID)
            guard !seenSourceAlbums.contains(sourceKey) else { continue }
            if let titleKey = normalizedAlbumTitleArtistKey(title: hit.title, artistName: hit.artistName),
               seenTitleArtists.contains(titleKey) {
                continue
            }
            seenSourceAlbums.insert(sourceKey)
            if let titleKey = normalizedAlbumTitleArtistKey(title: hit.title, artistName: hit.artistName) {
                seenTitleArtists.insert(titleKey)
            }
            result.append(hit)
        }
        return result
    }
}
