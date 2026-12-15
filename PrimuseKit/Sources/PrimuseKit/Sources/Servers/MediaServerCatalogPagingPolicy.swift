import Foundation

/// One library's slice of a catalogue page.
public struct MediaServerCatalogPageRequest: Sendable, Equatable {
    /// Index into the ordered segment list the page space was built from.
    public let segmentIndex: Int
    /// Offset inside that library, i.e. the provider's `StartIndex`.
    public let startIndex: Int
    /// Rows to ask that library for, i.e. the provider's `Limit`.
    public let limit: Int

    public init(segmentIndex: Int, startIndex: Int, limit: Int) {
        self.segmentIndex = segmentIndex
        self.startIndex = startIndex
        self.limit = limit
    }
}

/// Jellyfin and Emby page per library, while the resumable catalogue walk needs
/// one flat offset space it can checkpoint and resume in. This flattens the
/// libraries — in a fixed order, back to back — and translates a global offset
/// into the per-library requests that fill exactly one page.
///
/// Pages must stay full until the real end of the catalogue: the caller treats
/// a short page as terminal, so a page that stopped at a library boundary
/// instead of continuing into the next one would truncate the walk.
public enum MediaServerCatalogPagingPolicy {
    public static func totalCount(segmentCounts: [Int]) -> Int {
        segmentCounts.reduce(0) { $0 + max(0, $1) }
    }

    public static func pageRequests(
        offset: Int,
        pageSize: Int,
        segmentCounts: [Int]
    ) -> [MediaServerCatalogPageRequest] {
        guard offset >= 0, pageSize > 0 else { return [] }
        var requests: [MediaServerCatalogPageRequest] = []
        var cursor = offset
        var remaining = pageSize
        var base = 0
        for (index, rawCount) in segmentCounts.enumerated() {
            let count = max(0, rawCount)
            let end = base + count
            defer { base = end }
            guard remaining > 0, count > 0, cursor < end else { continue }
            let localStart = max(0, cursor - base)
            let limit = min(remaining, count - localStart)
            guard limit > 0 else { continue }
            requests.append(
                MediaServerCatalogPageRequest(
                    segmentIndex: index,
                    startIndex: localStart,
                    limit: limit
                )
            )
            remaining -= limit
            cursor += limit
        }
        return requests
    }
}

/// 整库扫描读哪些库。有音乐库时读音乐库；「混合内容」库（Emby 的混合内容、
/// Jellyfin 没指定类型的库）里也常放着歌，以前一律跳过。可混合库的目录和音乐库
/// 互相包含时，同一批文件会以两套条目 id 各进一次曲库，所以只有双方声明的目录都
/// 已知、且互不包含时才一起读。
public enum MediaServerLibrarySelectionPolicy {
    public static func isMusicLibrary(collectionType: String?) -> Bool {
        guard let type = collectionType?.lowercased() else { return false }
        return type == "music" || type == "artist"
    }

    /// Jellyfin 的「书籍」库(`books`)和 Emby 的有声书库(`audiobooks`)。里面的有声书
    /// 条目类型是 `AudioBook`,不是 `Audio`,所以这些库要单独问、单独归到有声。
    public static func isAudiobookLibrary(collectionType: String?) -> Bool {
        guard let type = collectionType?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
        return type == "books" || type == "audiobooks"
    }

    public static func contentKind(collectionType: String?) -> ServerLibraryContentKind {
        if isMusicLibrary(collectionType: collectionType) { return .music }
        if isAudiobookLibrary(collectionType: collectionType) { return .audiobooks }
        if isMixedLibrary(collectionType: collectionType) { return .mixed }
        return .other
    }

    public static func isMixedLibrary(collectionType: String?) -> Bool {
        guard let type = collectionType?.trimmingCharacters(in: .whitespaces).lowercased() else {
            return true
        }
        return type.isEmpty || type == "mixed"
    }

    public static func select<Library>(
        _ libraries: [Library],
        collectionType: (Library) -> String?,
        locations: (Library) -> [String]?,
        includesMixedLibraries: Bool
    ) -> [Library] {
        let isMusic = libraries.map { isMusicLibrary(collectionType: collectionType($0)) }
        guard isMusic.contains(true) else { return libraries }
        let music = zip(libraries, isMusic).filter(\.1).map(\.0)
        // 服务端明确标成有声书的库一起读:它们的条目是另一种类型,不会和音乐库重复,
        // 读进来之后按库归到有声。
        let isMusicOrAudiobooks = zip(libraries, isMusic).map { library, music in
            music || isAudiobookLibrary(collectionType: collectionType(library))
        }
        let musicAndAudiobooks = zip(libraries, isMusicOrAudiobooks).filter(\.1).map(\.0)
        guard includesMixedLibraries else { return musicAndAudiobooks }

        var musicRoots: [String] = []
        for library in music {
            let roots = normalizedLocations(locations(library))
            // A music library with unknown folders could contain anything.
            guard !roots.isEmpty else { return musicAndAudiobooks }
            musicRoots += roots
        }
        return zip(libraries, isMusicOrAudiobooks).compactMap { library, wanted in
            if wanted { return library }
            guard isMixedLibrary(collectionType: collectionType(library)) else { return nil }
            let roots = normalizedLocations(locations(library))
            guard !roots.isEmpty else { return nil }
            let disjoint = roots.allSatisfy { root in
                musicRoots.allSatisfy { !locationsOverlap(root, $0) }
            }
            return disjoint ? library : nil
        }
    }

    /// 同一目录，或一个在另一个里面。比较时不分大小写（Windows 上的服务端路径
    /// 不分），宁可多判重叠少读一个库，也不让同一批文件进两次。
    public static func locationsOverlap(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalizedLocation(lhs)
        let b = normalizedLocation(rhs)
        if a == "/" || b == "/" || a == b { return true }
        return a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }

    static func normalizedLocations(_ locations: [String]?) -> [String] {
        (locations ?? []).compactMap { location in
            location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil
                : normalizedLocation(location)
        }
    }

    static func normalizedLocation(_ location: String) -> String {
        var path = location
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .lowercased()
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path.isEmpty ? "/" : path
    }
}

/// 服务端资料库(Jellyfin/Emby 的库、Plex 的分区、Audiobookshelf 的 library)里装的是什么,
/// 按服务端自己的类型声明。
public enum ServerLibraryContentKind: String, Sendable, Codable, Hashable {
    case music
    /// Emby 的「混合内容」、Jellyfin 没指定类型的库。
    case mixed
    case audiobooks
    /// 播客库(Audiobookshelf)。
    case podcasts
    case other
}

/// 一个服务端资料库,给源设置里按库选「音乐 / 有声 / 不同步」用。
public struct ServerLibraryDescriptor: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let kind: ServerLibraryContentKind
    public let itemCount: Int?

    public init(id: String, name: String, kind: ServerLibraryContentKind, itemCount: Int? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.itemCount = itemCount
    }

    /// 服务端自己就说这是有声内容的库:第一次见到时默认归到有声。
    public var defaultsToSpokenWord: Bool {
        kind == .audiobooks || kind == .podcasts
    }
}

/// Navidrome(0.58 起)的多个资料库,在 Subsonic 接口里是「音乐文件夹」。Navidrome 没有
/// 有声书这种内容类型(歌曲的 type 恒为 music),官方的做法就是把有声书单独放一个库。
/// 歌曲条目不带库,但每张专辑只属于一个库(专辑 ID 里含库 ID),按库列一遍专辑就能给
/// 每首歌对上库。
public enum SubsonicLibraryScopePolicy {
    /// 服务端没有库类型,库名本身说明装的是有声内容(「有声书」「Audiobooks」「播客」)
    /// 时第一次见到默认归有声,用户改过的不再动。
    public static func kind(forLibraryName name: String) -> ServerLibraryContentKind {
        switch SpokenWordContentPolicy.genreKind(name) {
        case .podcast: return .podcasts
        case .spokenWord: return .audiobooks
        default: return .music
        }
    }

    /// 走查时带的 `musicFolderId`。没排除任何库就是 nil(不带参数,读全部);
    /// 全都排除了是空数组(一首都不读) —— 不能退回「不带参数」,那等于全读。
    public static func includedLibraryIDs(all: [String], excluded: Set<String>) -> [String]? {
        guard all.contains(where: excluded.contains) else { return nil }
        return all.filter { !excluded.contains($0) }
    }

    /// 专辑 → 库。同一张专辑出现在两个库里,说明服务器没按 `musicFolderId` 过滤,
    /// 对不上号:返回 nil,宁可不标也不标错。
    public static func libraryIDsByAlbumID(
        _ albumsByLibrary: [(libraryID: String, albumIDs: [String])]
    ) -> [String: String]? {
        var result: [String: String] = [:]
        for (libraryID, albumIDs) in albumsByLibrary {
            for albumID in albumIDs where !albumID.isEmpty {
                if let existing = result[albumID], existing != libraryID { return nil }
                result[albumID] = libraryID
            }
        }
        return result
    }
}

/// Plex 曲目的艺人。`grandparentTitle` 是专辑艺人，曲目艺人和它不同时 Plex 才另给
/// `originalTitle`，没给就是同一个人。文件名只在服务端的值读不出来时兜底：
/// 「03-01 - 歌名」这类文件名左边不一定是艺人。
public enum PlexTrackArtistPolicy {
    public static func trackArtist(
        originalTitle: String?,
        grandparentTitle: String?,
        filePath: String?
    ) -> String? {
        let albumArtist = MediaMetadataTextRepair.repaired(grandparentTitle)
        guard originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return albumArtist ?? MediaMetadataTextRepair.fileNameArtist(from: filePath)
        }
        // 另给了曲目艺人却读不出来时，专辑艺人是别人（合辑、合作专辑），文件名更接近这首歌。
        return MediaMetadataTextRepair.repaired(originalTitle)
            ?? MediaMetadataTextRepair.fileNameArtist(from: filePath)
            ?? albumArtist
    }
}
