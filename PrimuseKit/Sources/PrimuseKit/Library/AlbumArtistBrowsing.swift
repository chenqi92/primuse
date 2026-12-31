import Foundation

/// 资料库「艺术家」页列哪些人。
///
/// `allArtists` 列参与演唱的每一位：曲目艺人按分隔符拆开，合辑里的每位歌手、feat. 的嘉宾
/// 各占一项。`albumArtists` 只列专辑署名者，合作署名按同一套规则拆开，同一张专辑可以
/// 同时出现在各位署名者名下；合辑仍归在「群星 / Various Artists」这类名字下。
/// 专辑怎么合并跟这里无关，两种模式下专辑都一样。
public enum ArtistBrowseMode: String, CaseIterable, Sendable {
    case allArtists
    case albumArtists

    /// 本机偏好，不走 iCloud：iPhone / iPad / Mac 与电视各自一份，CarPlay 跟着手机。
    public static let storageKey = "library.artistBrowseMode"

    public static func resolved(_ rawValue: String?) -> ArtistBrowseMode {
        rawValue.flatMap(Self.init(rawValue:)) ?? .allArtists
    }
}

/// 「专辑艺术家」里不列名下只有单曲、EP 的人。本机偏好，默认关。
///
/// 合作单曲常把对方也署成专辑艺人；收整张专辑的人不想让这些人混进专辑艺术家。
/// 一张专辑算不算正式专辑：手动分类说了算；没有手动分类时，标签或标题认出是单曲/EP
/// 的不算，什么都没认出来又只有一首歌的也按单曲算（单曲常常就是一首歌一张专辑）。
/// 现场专辑算。只收了一首的正式专辑会被当成单曲，在「专辑分类」里改成专辑即可。
public enum AlbumArtistReleaseFilter {
    public static let storageKey = "library.albumArtistsHidesSinglesOnly"

    public static func countsAsFullRelease(
        categories: Set<AlbumReleaseCategory>,
        isManualChoice: Bool,
        songCount: Int
    ) -> Bool {
        guard !categories.isEmpty, !categories.isSubset(of: [.singleEP]) else { return false }
        if isManualChoice || categories.contains(.live) { return true }
        return songCount > 1
    }

    /// 只留下名下至少有一张正式专辑的人，顺序不变。
    public static func artists(
        _ artists: [Artist],
        albumIDsByArtistID: [String: Set<String>],
        isFullRelease: (String) -> Bool
    ) -> [Artist] {
        var verdicts: [String: Bool] = [:]
        return artists.filter { artist in
            (albumIDsByArtistID[artist.id] ?? []).contains { albumID in
                if let known = verdicts[albumID] { return known }
                let verdict = isFullRelease(albumID)
                verdicts[albumID] = verdict
                return verdict
            }
        }
    }
}

/// 「专辑艺术家」列表与只当过专辑艺人的那些人名下的专辑。
public struct AlbumArtistIndex: Sendable {
    /// 每位专辑艺人一项，和曲目艺人列表同样按名字排好。专辑数是他名下的专辑；
    /// 歌曲数与艺人页一致：也唱歌的人是他唱的歌数，只当专辑艺人的人（如「群星」）
    /// 是名下专辑的曲目合计。
    public var artists: [Artist]
    /// 全部专辑署名者 → 他名下的专辑；合作署名共享同一张专辑，不创建专辑副本。
    public var albumIDsByArtistID: [String: Set<String>]
    /// 不是任何曲目艺人的专辑艺人（如「群星」）→ 他名下的专辑，
    /// 按专辑的顺序。这些人没有自己署名的歌，艺人页的歌从这些专辑里取。
    public var albumIDsByAlbumOnlyArtistID: [String: [String]]

    public init(
        artists: [Artist] = [],
        albumIDsByArtistID: [String: Set<String>] = [:],
        albumIDsByAlbumOnlyArtistID: [String: [String]] = [:]
    ) {
        self.artists = artists
        self.albumIDsByArtistID = albumIDsByArtistID
        self.albumIDsByAlbumOnlyArtistID = albumIDsByAlbumOnlyArtistID
    }

    public static let empty = AlbumArtistIndex()
}

/// 专辑署名（`Album` → 各专辑艺人）的统一解析规则。
///
/// 专辑分组身份仍保持整张专辑一个 `album.id` / `album.artistName`，保证同专辑不同曲目
/// 参与者正常分在同一张专辑；这里只在归属索引、艺人页分架和专辑页跳转时，把合作专辑
/// 对应到每一位专辑艺人。
public enum AlbumArtistCreditPolicy {
    /// 清洗并按分组键去重，保持原先后顺序。
    public static func distinctNormalizedNames(_ names: [String]?) -> [String] {
        guard let names, !names.isEmpty else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(names.count)
        for raw in names {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let normalized = trimmed.precomposedStringWithCanonicalMapping
            let key = ArtistIdentityPolicy.groupingKey(normalized)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(normalized)
        }
        return result
    }

    /// 仅当歌曲自带的结构化多专辑艺人未被推断覆盖（与专辑生效署名一致）时采信，
    /// 避免合辑/OST 或独唱专辑折叠合唱曲时把客串署名误升格为整张专辑的专辑艺人。
    public static func validatedSourceArtistNames(
        songAlbumArtistName: String?,
        candidate: [String]?,
        effectiveAlbumArtistName: String
    ) -> [String]? {
        let names = distinctNormalizedNames(candidate)
        guard names.count > 1, let songAlbumArtistName else { return nil }
        let songKey = ArtistIdentityPolicy.groupingKey(songAlbumArtistName)
        let effectiveKey = ArtistIdentityPolicy.groupingKey(effectiveAlbumArtistName)
        guard !songKey.isEmpty, songKey == effectiveKey else { return nil }
        return names
    }

    /// 解析一张专辑的所有归属署名（id + 显示名）。
    ///
    /// 顺序：
    /// 1. 服务端/标签原生提供的多值 `album.sourceArtistNames`（≥2 人）优先；
    /// 2. 曲目索引已确认的单一艺人（含乐队原名）保留整体身份；
    /// 3. 按用户配置的分隔符（`ArtistNameParser`）拆；
    /// 4. 尚未重扫的旧库若带 OpenSubsonic / Navidrome 展示拼接符 `" • "`（U+2022），
    ///    仅当不在受保护名单且拆出的每一段都是曲库已知曲目艺人时回退拆开，绝不误拆中文间隔号 `·` 或真实乐队名。
    public static func resolvedCredits(
        for album: Album,
        configuration: ArtistNameConfiguration,
        isKnownTrackArtist: (String) -> Bool,
        knownTrackArtistName: (String) -> String? = { _ in nil },
        artistID: (String) -> String
    ) -> [(id: String, name: String?)] {
        guard let originalID = album.artistID, !originalID.isEmpty else { return [] }
        let native = distinctNormalizedNames(album.sourceArtistNames)
        if native.count > 1 {
            return deduplicatedCredits(native, artistID: artistID)
        }
        if isKnownTrackArtist(originalID) {
            return [(originalID, knownTrackArtistName(originalID) ?? album.artistName)]
        }
        let normalized = configuration.normalized()
        let names = ArtistNameParser.names(rawName: album.artistName, configuration: normalized)
        if names.isEmpty { return [(originalID, nil)] }
        if names.count > 1 {
            return deduplicatedCredits(names, artistID: artistID)
        }
        if let raw = album.artistName,
           let bulletNames = knownBulletDisplayCredits(
               rawName: raw,
               configuration: normalized,
               isKnownTrackArtist: isKnownTrackArtist,
               artistID: artistID
           ) {
            return deduplicatedCredits(bulletNames, artistID: artistID)
        }
        if ArtistIdentityPolicy.groupingKey(names[0]) == ArtistIdentityPolicy.groupingKey(album.artistName ?? "") {
            return [(originalID, names[0])]
        }
        return deduplicatedCredits(names, artistID: artistID)
    }

    /// 针对未重扫旧库的保守兜底：仅拆 Navidrome 默认展示拼接串 `" • "`，且要求每一段都命中已知曲目艺人。
    public static func knownBulletDisplayCredits(
        rawName: String,
        configuration: ArtistNameConfiguration,
        isKnownTrackArtist: (String) -> Bool,
        artistID: (String) -> String
    ) -> [String]? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains(" • ") else { return nil }
        let protected = configuration.protectedNames.contains {
            $0.compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
        }
        guard !protected else { return nil }
        let pieces = distinctNormalizedNames(trimmed.components(separatedBy: " • "))
        guard pieces.count > 1 else { return nil }
        guard pieces.allSatisfy({ isKnownTrackArtist(artistID($0)) }) else { return nil }
        return pieces
    }

    private static func deduplicatedCredits(
        _ names: [String],
        artistID: (String) -> String
    ) -> [(id: String, name: String?)] {
        var seen = Set<String>()
        var result: [(id: String, name: String?)] = []
        result.reserveCapacity(names.count)
        for name in names {
            let id = artistID(name)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            result.append((id, name))
        }
        return result
    }
}

public enum AlbumArtistIndexBuilder {
    private struct CreditKey: Hashable {
        let id: String
        let name: String?
        let sourceArtistNames: [String]?
    }

    /// - Parameters:
    ///   - albums: 可见专辑。`artistID` 与艺人 id 是同一套哈希（专辑分组名的 groupingKey）。
    ///   - trackArtists: 可见的曲目艺人，已按名字排好序。
    ///   - trackArtistsByID: 同一批曲目艺人按 id 查。
    ///
    /// 同一个人两边都有时沿用曲目艺人的显示名和头像，列表里的名字和点进去的艺人页一致。
    /// 顺序直接沿用 `trackArtists` 已经排好的，只给只当过专辑艺人的那几位排序再归并进去：
    /// 整库艺人再按区域规则排一遍是一笔不小的开销，曲库刷新时要反复做。
    public static func build(
        albums: [Album],
        trackArtists: [Artist],
        trackArtistsByID: [String: Artist],
        configuration: ArtistNameConfiguration,
        artistID: (String) -> String
    ) -> AlbumArtistIndex {
        let configuration = configuration.normalized()
        var albumCountByID: [String: Int] = [:]
        var songCountByID: [String: Int] = [:]
        var albumIDsByArtistID: [String: Set<String>] = [:]
        var albumOnlyAlbumIDs: [String: [String]] = [:]
        var albumOnlyNameByID: [String: String] = [:]
        var creditsByKey: [CreditKey: [(id: String, name: String?)]] = [:]
        for album in albums {
            guard let originalID = album.artistID, !originalID.isEmpty else { continue }
            let key = CreditKey(id: originalID, name: album.artistName, sourceArtistNames: album.sourceArtistNames)
            let credits: [(id: String, name: String?)]
            if let cached = creditsByKey[key] {
                credits = cached
            } else {
                credits = AlbumArtistCreditPolicy.resolvedCredits(
                    for: album,
                    configuration: configuration,
                    isKnownTrackArtist: { trackArtistsByID[$0] != nil },
                    knownTrackArtistName: { trackArtistsByID[$0]?.name },
                    artistID: artistID
                )
                creditsByKey[key] = credits
            }
            for (id, name) in credits {
                guard albumIDsByArtistID[id, default: []].insert(album.id).inserted else { continue }
                albumCountByID[id, default: 0] += 1
                songCountByID[id, default: 0] += album.songCount
                guard trackArtistsByID[id] == nil else { continue }
                albumOnlyAlbumIDs[id, default: []].append(album.id)
                if albumOnlyNameByID[id] == nil, let name {
                    albumOnlyNameByID[id] = name
                }
            }
        }
        guard !albumCountByID.isEmpty else { return .empty }

        var shared: [Artist] = []
        shared.reserveCapacity(albumCountByID.count - albumOnlyAlbumIDs.count)
        for artist in trackArtists {
            guard let albumCount = albumCountByID[artist.id] else { continue }
            var entry = artist
            entry.albumCount = albumCount
            // 歌曲数保持曲目艺人的口径: 艺人页列的是这个人唱的歌。按专辑累加会把合辑、
            // 合作专辑里别人唱的歌也算进来, 列表上的数字就比点进去的多。
            shared.append(entry)
        }

        var albumOnly: [Artist] = albumOnlyNameByID.map { id, name in
            Artist(
                id: id,
                name: name,
                albumCount: albumCountByID[id] ?? 0,
                songCount: songCountByID[id] ?? 0
            )
        }
        albumOnly.sort(by: precedes)

        return AlbumArtistIndex(
            artists: merged(shared, albumOnly),
            albumIDsByArtistID: albumIDsByArtistID,
            albumIDsByAlbumOnlyArtistID: albumOnlyAlbumIDs.filter { albumOnlyNameByID[$0.key] != nil }
        )
    }

    /// 与曲目艺人列表同一个口径（名字的二进制排序键 `LibrarySortKey`），键一样时按 id 定先后。
    static func precedes(_ lhs: Artist, _ rhs: Artist) -> Bool {
        switch LibrarySortKey.compare(lhs.name, rhs.name) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return lhs.id < rhs.id
        }
    }

    /// 只当过专辑艺人的通常只有几位到几百位：逐个二分找插入点，比较次数随它们的人数走，
    /// 不随整库艺人数走。
    private static func merged(_ lhs: [Artist], _ rhs: [Artist]) -> [Artist] {
        guard !rhs.isEmpty else { return lhs }
        guard !lhs.isEmpty else { return rhs }
        var result: [Artist] = []
        result.reserveCapacity(lhs.count + rhs.count)
        var start = 0
        for item in rhs {
            // 第一个排在 item 后面的曲目艺人；rhs 已排好，从上一个插入点往后找。
            var low = start
            var high = lhs.count
            while low < high {
                let mid = (low + high) / 2
                if precedes(item, lhs[mid]) { high = mid } else { low = mid + 1 }
            }
            result.append(contentsOf: lhs[start..<low])
            result.append(item)
            start = low
        }
        result.append(contentsOf: lhs[start...])
        return result
    }
}

/// 艺人页的发行日期。保留来源的精度，月份或日期缺失时不补一月或一日。
public struct ArtistReleaseDate: Equatable, Comparable, Sendable {
    public let year: Int
    public let month: Int?
    public let day: Int?

    public init?(year: Int, month: Int? = nil, day: Int? = nil) {
        guard (1...9999).contains(year) else { return nil }
        if let month {
            guard (1...12).contains(month) else { return nil }
            if let day, !(1...Self.days(in: month, year: year)).contains(day) { return nil }
        } else if day != nil { return nil }
        self.year = year
        self.month = month
        self.day = day
    }

    /// 发行日是日历日期，保留来源实际给出的精度，不经过本地时区转换。
    public init?(text: String) {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (4...10).contains(input.utf8.count) else { return nil }
        let parts = input.split(omittingEmptySubsequences: false) { $0 == "-" || $0 == "/" || $0 == "." }
        guard parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        if parts.count == 1 {
            guard [4, 6, 8].contains(input.count), input.count == 4 || input.first != "0" else { return nil }
            self.init(tag: Int(input))
        } else {
            guard parts.count <= 3, parts[0].count == 4, parts.dropFirst().allSatisfy({ $0.count <= 2 }),
                  let year = Int(parts[0]), let month = Int(parts[1]) else { return nil }
            self.init(year: year, month: month, day: parts.count == 3 ? Int(parts[2]) : nil)
        }
    }

    /// 只有精确到月或日时才额外保存标签。年仍由歌曲的四位年份列负责。
    public var detailTag: Int? {
        guard let month else { return nil }
        return day.map { year * 10_000 + month * 100 + $0 } ?? year * 100 + month
    }

    public static func detailTag(from metadata: String?) -> Int? {
        guard let metadata else { return nil }
        let text = metadata.prefix { $0 != "T" && $0 != " " }
        return Self(text: String(text))?.detailTag
    }

    public static func text(year: Int?, detailTag: Int?) -> String? {
        if let date = Self(tag: detailTag), date.year == year { return date.text }
        return Self(tag: year)?.text ?? year.map(String.init)
    }

    /// 兼容年份字段里完整保留下来的 YYYYMM 或 YYYYMMDD。只用来展示，不改原来的标签。
    public init?(tag: Int?) {
        guard let tag else { return nil }
        switch tag {
        case 100_000...999_999:
            self.init(year: tag / 100, month: tag % 100)
        case 10_000_000...99_999_999:
            self.init(year: tag / 10_000, month: tag / 100 % 100, day: tag % 100)
        default:
            self.init(year: tag)
        }
    }

    public static func days(in month: Int, year: Int) -> Int {
        switch month {
        case 2: year.isMultiple(of: 400) || year.isMultiple(of: 4) && !year.isMultiple(of: 100) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    public var text: String {
        guard let month else { return String(year) }
        let prefix = String(format: "%04d-%02d", year, month)
        return day.map { prefix + String(format: "-%02d", $0) } ?? prefix
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.year, lhs.month ?? 0, lhs.day ?? 0) < (rhs.year, rhs.month ?? 0, rhs.day ?? 0)
    }
}

/// 艺人页的专辑：他发行的（专辑署名是他）与他参与的（专辑里有他唱的歌、署名是别人）。
/// iPhone / iPad / Mac 与 Apple TV 的艺人页用同一套归属与先后，几端列出的是同一批专辑、同样的顺序。
public enum ArtistAlbumShelfPolicy {
    public struct Partition: Equatable, Sendable {
        /// 他发行的，按 `precedes` 排好。
        public var releases: [Album]
        /// 他参与的（合辑、别人的专辑里收了他唱的歌），按 `precedes` 排好。
        public var appearsOn: [Album]

        public init(releases: [Album] = [], appearsOn: [Album] = []) {
            self.releases = releases
            self.appearsOn = appearsOn
        }

        /// 两边合计几张；同一张不会两边都有。
        public var albumCount: Int { releases.count + appearsOn.count }
    }

    /// 发行的专辑里属于某一类（专辑 / 单曲与 EP / 现场）的那一排。
    public struct ReleaseShelf: Equatable, Sendable {
        public var category: AlbumReleaseCategory
        public var albums: [Album]

        public init(category: AlbumReleaseCategory, albums: [Album]) {
            self.category = category
            self.albums = albums
        }
    }

    /// 算不算他发行的：专辑艺人索引记在他名下（合作署名拆开后有他）、专辑的艺人 id 就是他，
    /// 或专辑艺人写的就是他的名字（不分大小写、变音符号与全半角）。
    /// - Parameter displayName: 艺人页显示的名字，已去掉首尾空白。
    public static func isRelease(
        _ album: Album,
        artistID: String,
        displayName: String,
        isCredited: Bool
    ) -> Bool {
        if isCredited { return true }
        if album.artistID == artistID { return true }
        guard let albumArtist = album.artistName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !albumArtist.isEmpty else { return false }
        return albumArtist.compare(
            displayName,
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        ) == .orderedSame
    }

    /// 把整库专辑分成他发行的与他参与的，两边都按 `precedes` 排好；两边都不沾的不要。
    /// 要把整库专辑过一遍：电视在后台调，手机按专辑表与署名索引的修订号记住结果。
    /// - Parameters:
    ///   - songAlbumIDs: 他唱的歌所在的专辑。
    ///   - isCredited: 专辑艺人索引里这张专辑记不记在他名下。
    public static func partition(
        albums: [Album],
        artistID: String,
        displayName: String,
        songAlbumIDs: Set<String>,
        isCredited: (Album) -> Bool
    ) -> Partition {
        var releases: [Album] = []
        var appearsOn: [Album] = []
        for album in albums {
            if isRelease(album, artistID: artistID, displayName: displayName, isCredited: isCredited(album)) {
                releases.append(album)
            } else if songAlbumIDs.contains(album.id) {
                appearsOn.append(album)
            }
        }
        return Partition(
            releases: releases.sorted(by: precedes),
            appearsOn: appearsOn.sorted(by: precedes)
        )
    }

    /// 先排已知的年月日，同月只知月份的排在该月末尾，只知年份的排在该年末尾。
    /// 同日或同样缺少日期时按标题自然顺序和专辑 id 排，和扫描顺序无关。
    public static func precedes(_ lhs: Album, _ rhs: Album) -> Bool {
        precedes(lhs, rhs, dates: [:])
    }

    public static func precedes(_ lhs: Album, _ rhs: Album, dates: [String: ArtistReleaseDate]) -> Bool {
        let left = dates[lhs.id] ?? ArtistReleaseDate(tag: lhs.year)
        let right = dates[rhs.id] ?? ArtistReleaseDate(tag: rhs.year)
        if left != right {
            guard let left else { return false }
            guard let right else { return true }
            return left > right
        }
        let order = lhs.title.localizedStandardCompare(rhs.title)
        return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
    }

    /// 发行的专辑按分类分排，依 `AlbumReleaseCategory.allCases` 的顺序（专辑、单曲与 EP、现场）；
    /// 每排保持传入的先后，一张专辑可以同时在几排里（现场专辑也是专辑），空的排不要。
    public static func releaseShelves(
        _ releases: [Album],
        categories: (Album) -> Set<AlbumReleaseCategory>
    ) -> [ReleaseShelf] {
        let resolved = releases.map(categories)
        return AlbumReleaseCategory.allCases.compactMap { category in
            let albums = releases.indices.compactMap { resolved[$0].contains(category) ? releases[$0] : nil }
            return albums.isEmpty ? nil : ReleaseShelf(category: category, albums: albums)
        }
    }
}
