import Foundation
import Observation

public enum AlbumReleaseCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case album, singleEP, live
    public var id: String { rawValue }
    public var titleKey: String {
        switch self {
        case .album: "release_category_album"
        case .singleEP: "release_category_single_ep"
        case .live: "release_category_live"
        }
    }
}

public enum AlbumReleaseClassification {
    public static func categories(title: String, releaseTypes: [String]) -> Set<AlbumReleaseCategory> {
        var result = explicitCategories(releaseType: releaseTypes.joined(separator: ";"))
        if !result.isEmpty { return result }

        if matches(singleTitle, title) {
            result.insert(.singleEP)
        }
        if matches(liveTitle, title) {
            result.insert(.live)
        }
        // Track count is deliberately not a release type: a partially imported album can have one song.
        return result.isEmpty ? [.album] : result
    }

    static func explicitCategories(releaseType: String) -> Set<AlbumReleaseCategory> {
        guard !releaseType.isEmpty else { return [] }
        var result = Set<AlbumReleaseCategory>()
        if matches(singleType, releaseType) { result.insert(.singleEP) }
        if matches(liveType, releaseType) { result.insert(.live) }
        if matches(albumType, releaseType) { result.insert(.album) }
        return result
    }

    private static let singleType = try! NSRegularExpression(pattern: #"\b(single|ep)\b|单曲|單曲|迷你专辑|迷你專輯"#, options: .caseInsensitive)
    private static let liveType = try! NSRegularExpression(pattern: #"\blive\b|现场|現場|演唱会|演唱會"#, options: .caseInsensitive)
    private static let albumType = try! NSRegularExpression(pattern: #"\balbum\b|录音室专辑|錄音室專輯"#, options: .caseInsensitive)

    static func indicatesCompilation(title: String?, releaseType: String?) -> Bool {
        hasCompilationMarker(releaseType) || hasCompilationMarker(title)
    }

    /// 正则字面量每次执行到都要重新解析、编译一遍，整库遍历时每首同名单曲都会走到这里。先扫一遍字符，
    /// 一定没有标记的直接答，只有可能有的才交给正则，判断结果不变。
    private static func hasCompilationMarker(_ text: String?) -> Bool {
        guard let text, mayHaveCompilationMarker(text) else { return false }
        return text.contains(#/(?i)\b(?:compilation|soundtrack|original score|ost)\b|合[辑輯]|原[声聲]|配[乐樂]/#)
    }

    /// 宁可多放行：返回 false 时正则一定不匹配。
    static func mayHaveCompilationMarker(_ text: String) -> Bool {
        var copy = text
        let (hasLatinMarker, isASCII) = copy.withUTF8 { bytes in
            (mayHaveLatinCompilationMarker(bytes), bytes.allSatisfy { $0 < 0x80 })
        }
        if hasLatinMarker { return true }
        if isASCII { return false }
        var previous: UInt32 = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x8F91, 0x8F2F: if previous == 0x5408 { return true } // 合[辑輯]
            case 0x58F0, 0x8072: if previous == 0x539F { return true } // 原[声聲]
            case 0x4E50, 0x6A02: if previous == 0x914D { return true } // 配[乐樂]
            // 兼容汉字里有与「樂」规范等价的写法，交给正则认。
            case 0xF900...0xFAFF, 0x2F800...0x2FA1F: return true
            default: break
            }
            previous = scalar.value
        }
        return false
    }

    private static let latinCompilationMarkers = ["compilation", "soundtrack", "original score", "ost"].map { Array($0.utf8) }

    private static func mayHaveLatinCompilationMarker(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        func isWordByte(_ byte: UInt8) -> Bool {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x5F, 0x61...0x7A: true
            default: false
            }
        }
        for start in bytes.indices {
            let first = bytes[start] | 0x20
            guard first == 0x63 || first == 0x73 || first == 0x6F else { continue } // c s o
            // 两个英文字母、数字之间不是词的边界。
            if start > 0, isWordByte(bytes[start - 1]) { continue }
            for marker in latinCompilationMarkers where marker[0] == first {
                var offset = 1
                while offset < marker.count, start + offset < bytes.count {
                    let byte = bytes[start + offset]
                    // 忽略大小写时可能与英文字母相等的非英文字符（İ、ı、ſ、开尔文符号）都以这几个字节开头。
                    if byte == 0xC4 || byte == 0xC5 || byte == 0xE2 { return true }
                    let folded = (0x41...0x5A).contains(byte) ? byte | 0x20 : byte
                    guard folded == marker[offset] else { break }
                    offset += 1
                }
                guard offset == marker.count else { continue }
                let end = start + offset
                if end == bytes.count || !isWordByte(bytes[end]) { return true }
            }
        }
        return false
    }

    private static let singleTitle = try! NSRegularExpression(pattern: #"(?:^|[\s\-–—(（\[])\b(?:single|ep)\b(?:$|[\s)）\]])|(?:单曲|單曲|迷你专辑|迷你專輯)$"#, options: .caseInsensitive)
    private static let liveTitle = try! NSRegularExpression(pattern: #"(?:^live$|^live\s+(?:at|in|from)\b|[（(\[]live\b|[\s\-–—]live$)|现场|現場|演唱会|演唱會"#, options: .caseInsensitive)

    /// 只在艺人页「单曲与 EP」里细分，沿用发行分类认得出的标签和标题边界。
    static func shortReleases(in text: String, isTitle: Bool) -> Set<ArtistShortReleases.Filter> {
        let expression = isTitle ? singleTitle : singleType
        var result = Set<ArtistShortReleases.Filter>()
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            result.insert(text[range].contains(#/(?i)\bep\b|迷你专辑|迷你專輯/#) ? .ep : .single)
        }
        return result
    }

    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

/// 「歌名就是专辑名」的判断。整库判定专辑艺术家、分组重建、逐首写入都会对每首歌问一遍，
/// 绝大多数歌名与专辑名第一个字就不同，先逐字比，认得准的不同直接答，认不准的才交给 Foundation 与正则。
extension AlbumArtistInferencePolicy {
    static func matchesSingleTitle(_ trackTitle: String?, albumTitle: String?) -> Bool {
        guard let title = trimmed(trackTitle), let album = trimmed(albumTitle) else { return false }
        if title == album { return true }
        if isCertainlyNotPrefix(title, of: album) { return false }
        guard let prefix = album.range(of: title, options: [.anchored, .caseInsensitive, .widthInsensitive]) else {
            return false
        }
        if prefix.upperBound == album.endIndex { return true }
        let suffix = album[prefix.upperBound...]
        // 下面的写法只会以这几个字符收尾；正则字面量每次执行都要重新编译，收尾对不上的不必建。
        guard let last = suffix.unicodeScalars.last, "eE)）".unicodeScalars.contains(last) else { return false }
        return suffix.wholeMatch(of: #/(?i)\h*(?:[-–—]\h*single|[(（](?:single|单曲|單曲)[)）])/#) != nil
    }

    /// `title` 一定不是 `album` 的开头（忽略大小写与全角半角）。只比两边都认得准的字符，碰到别的就返回 false。
    static func isCertainlyNotPrefix(_ title: String, of album: String) -> Bool {
        var albumScalars = album.unicodeScalars.makeIterator()
        for scalar in title.unicodeScalars {
            guard let wanted = plainValue(scalar) else { return false }
            guard let next = albumScalars.next() else { return true }
            guard let found = plainValue(next) else { return false }
            if wanted != found { return true }
        }
        return false
    }

    /// 折叠后只等于自己的字符：ASCII 可见字符（字母折成小写）与基本区汉字。
    private static func plainValue(_ scalar: Unicode.Scalar) -> UInt32? {
        switch scalar.value {
        case 0x41...0x5A: return scalar.value | 0x20
        case 0x20...0x7E, 0x4E00...0x9FFF: return scalar.value
        default: return nil
        }
    }
}

/// 只保存当前艺人这一排的细分。手动归入这排又没有细分依据的专辑仍在「全部」里。
public struct ArtistShortReleases: Equatable, Sendable {
    public enum Filter: String, CaseIterable, Sendable {
        case all, single, ep
    }

    private let kinds: [String: Set<Filter>]
    public let filters: [Filter]

    public init(albums: [Album] = [], explicit: [String: Set<Filter>] = [:]) {
        var kinds: [String: Set<Filter>] = [:]
        var counts: [Filter: Int] = [:]
        for album in albums {
            let tags = explicit[album.id] ?? []
            let resolved = tags.isEmpty
                ? AlbumReleaseClassification.shortReleases(in: album.title.trimmingCharacters(in: .whitespacesAndNewlines), isTitle: true)
                : tags
            kinds[album.id] = resolved
            for kind in resolved { counts[kind, default: 0] += 1 }
        }
        self.kinds = kinds
        filters = Filter.allCases.filter {
            let count = counts[$0, default: 0]
            return $0 == .all || (count > 0 && count < albums.count)
        }
    }

    public func albums(_ albums: [Album], showing filter: Filter) -> [Album] {
        guard filter != .all, filters.contains(filter) else { return albums }
        // 分类或来源刚变、这排的新标签还在读时，不用旧筛选把新专辑藏起来。
        guard kinds.count == albums.count, albums.allSatisfy({ kinds[$0.id] != nil }) else { return albums }
        return albums.filter { kinds[$0.id]?.contains(filter) == true }
    }
}

/// 一张专辑自动认出的发行类别:歌上的发行类型标签认得出的取它们的并集,一首都没有时看专辑标题(去掉首尾空白)。
/// 内存里的 `AlbumReleaseMetadataIndex` 与曲库目录里存的那一份(`album.releaseTitleFlags` 加各源统计的
/// `releaseFlags`)都经这里,口径只有这一份。
public enum AlbumReleaseCategoryRule {
    /// 三种类别各一位,存进目录的整数列。
    public struct Flags: OptionSet, Sendable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue & 0b111 }
        public static let album = Flags(rawValue: 1)
        public static let singleEP = Flags(rawValue: 2)
        public static let live = Flags(rawValue: 4)

        public init(_ categories: Set<AlbumReleaseCategory>) {
            var flags: Flags = []
            if categories.contains(.album) { flags.insert(.album) }
            if categories.contains(.singleEP) { flags.insert(.singleEP) }
            if categories.contains(.live) { flags.insert(.live) }
            self = flags
        }

        public var categories: Set<AlbumReleaseCategory> {
            var result = Set<AlbumReleaseCategory>()
            if contains(.album) { result.insert(.album) }
            if contains(.singleEP) { result.insert(.singleEP) }
            if contains(.live) { result.insert(.live) }
            return result
        }
    }

    /// 一首歌的发行类型标签认出的类别;没有标签、空的、认不出的为空。
    public static func explicitFlags(releaseType: String?) -> Flags {
        guard let releaseType, !releaseType.isEmpty else { return [] }
        return Flags(AlbumReleaseClassification.explicitCategories(releaseType: releaseType))
    }

    /// 专辑标题这一条(没有一首认得出的标签时用);从不为空(什么都不像时是「专辑」)。
    public static func titleFlags(_ title: String) -> Flags {
        Flags(AlbumReleaseClassification.categories(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines), releaseTypes: []
        ))
    }

    /// 合起来:歌上的标签有认得出的就是它们,否则是标题那一条。
    public static func categories(explicit: Flags, title: Flags) -> Set<AlbumReleaseCategory> {
        (explicit.isEmpty ? title : explicit).categories
    }

    /// 一张专辑按它的标题与这些歌的发行类型标签自动认出的类别(各首的标签认出的取并集,一首都没有时看标题):
    /// 手动改分类时的起点(`AlbumReleaseCategoryStore.categories(album:songs:)`)也走这里,与列表、详情页显示的同一个口径。
    public static func categories(title: String, releaseTypes: some Sequence<String?>) -> Set<AlbumReleaseCategory> {
        let explicit = releaseTypes.reduce(into: Flags()) { $0.formUnion(explicitFlags(releaseType: $1)) }
        return explicit.isEmpty ? titleFlags(title).categories : categories(explicit: explicit, title: [])
    }
}

/// Aggregated release tags, without retaining songs or a second song-ID index.
/// Populate alongside the library's existing visible-song pass, then patch changed rows.
public struct AlbumReleaseMetadataIndex: Sendable {
    private struct Counts: Sendable {
        var album = 0
        var single = 0
        var live = 0
        var categories: Set<AlbumReleaseCategory> {
            var result = Set<AlbumReleaseCategory>()
            if album > 0 { result.insert(.album) }
            if single > 0 { result.insert(.singleEP) }
            if live > 0 { result.insert(.live) }
            return result
        }
        var isEmpty: Bool { album == 0 && single == 0 && live == 0 }
        mutating func add(_ categories: Set<AlbumReleaseCategory>, delta: Int) {
            if categories.contains(.album) { album += delta }
            if categories.contains(.singleEP) { single += delta }
            if categories.contains(.live) { live += delta }
        }
    }
    private var counts: [String: Counts] = [:]
    private var typeCache: [String: Set<AlbumReleaseCategory>] = [:]
    private var results: [String: Set<AlbumReleaseCategory>] = [:]

    public init() {}
    public var albumCount: Int { results.count }

    public mutating func include(_ song: Song) {
        adjust(song, delta: 1)
    }

    public mutating func prepare(albums: [Album]) {
        results.reserveCapacity(albums.count)
        for album in albums { refresh(albumID: album.id, title: album.title) }
    }

    public func categories(albumID: String) -> Set<AlbumReleaseCategory> {
        results[albumID] ?? [.album]
    }

    public mutating func remove(_ song: Song) {
        adjust(song, delta: -1)
        if let id = song.albumID { refresh(albumID: id, title: song.albumTitle ?? "") }
    }

    @discardableResult
    public mutating func replace(_ previous: Song, with updated: Song) -> Bool {
        guard previous.albumID != updated.albumID
                || previous.albumTitle != updated.albumTitle
                || previous.contentMetadata?.releaseType != updated.contentMetadata?.releaseType else { return false }
        adjust(previous, delta: -1)
        adjust(updated, delta: 1)
        if let id = previous.albumID { refresh(albumID: id, title: previous.albumTitle ?? "") }
        if let id = updated.albumID { refresh(albumID: id, title: updated.albumTitle ?? "") }
        return true
    }

    private mutating func adjust(_ song: Song, delta: Int) {
        guard let id = song.albumID, let type = song.contentMetadata?.releaseType, !type.isEmpty else { return }
        let categories: Set<AlbumReleaseCategory>
        if let cached = typeCache[type] { categories = cached }
        else {
            categories = AlbumReleaseClassification.explicitCategories(releaseType: type)
            // Malformed per-track tags must not make the memo grow with the song count.
            if typeCache.count >= 512 { typeCache.removeAll(keepingCapacity: true) }
            typeCache[type] = categories
        }
        guard !categories.isEmpty else { return }
        counts[id, default: Counts()].add(categories, delta: delta)
        if counts[id]?.isEmpty == true { counts[id] = nil }
    }

    private mutating func refresh(albumID: String, title: String) {
        let explicit = AlbumReleaseCategoryRule.Flags(counts[albumID]?.categories ?? [])
        // 标题那一条只在没有认得出的标签时才算(正则不便宜)。
        results[albumID] = explicit.isEmpty
            ? AlbumReleaseCategoryRule.titleFlags(title).categories
            : AlbumReleaseCategoryRule.categories(explicit: explicit, title: [])
    }
}

/// Song IDs keep a manual choice attached when editing artist tags changes the derived album ID.
///
/// Choices travel between the listener's iPhone, iPad and Mac through iCloud
/// (`syncDocument` / `merge`): each one carries the moment it was made and,
/// per album or song key, the later one wins. Clearing a choice leaves a dated
/// marker so it does not come back from another device.
@MainActor @Observable
public final class AlbumReleaseCategoryStore {
    public static let shared = AlbumReleaseCategoryStore()
    fileprivate struct Entry: Codable, Sendable {
        var categories: Set<AlbumReleaseCategory>
        var revision: Int
        /// When the choice was made (seconds since 1970). Choices saved before
        /// syncing existed have none and lose to any dated one.
        var updatedAt: Double?

        /// Later by time, then by this device's counter.
        func isNewer(than other: Entry?) -> Bool {
            guard let other else { return true }
            let mine = updatedAt ?? 0
            let theirs = other.updatedAt ?? 0
            if mine != theirs { return mine > theirs }
            return revision > other.revision
        }
    }
    private var entries: [String: Entry]
    /// Keys cleared on some device, and when.
    private var cleared: [String: Double]
    public private(set) var revision = 0
    /// Runs after a choice made on this device is saved; not after a merge.
    @ObservationIgnored public var onLocalChange: (() -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    private static let storageKey = "library.releaseCategories.v1"
    private static let clearedKey = "library.releaseCategories.cleared.v1"
    /// Markers older than this have reached every device that still syncs.
    static let clearedRetention: TimeInterval = 365 * 24 * 60 * 60

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        cleared = defaults.data(forKey: Self.clearedKey)
            .flatMap { try? JSONDecoder().decode([String: Double].self, from: $0) } ?? [:]
    }

    public struct Snapshot: Sendable {
        fileprivate let entries: [String: Entry]
        public var isEmpty: Bool { entries.isEmpty }

        /// 按歌记的那些手动选择所在的歌 id(歌曲模型不在内存里时先从曲库目录查出它们的专辑,再交给 `resolved`)。
        public var songIDs: [String] {
            entries.keys.compactMap { $0.hasPrefix("song:") ? String($0.dropFirst(5)) : nil }
        }

        /// Only visits manual choices, resolving song IDs through an existing lookup.
        public func resolved(
            albumIDForSong: (String) -> String?,
            isCancelled: () -> Bool = { false }
        ) -> [String: Set<AlbumReleaseCategory>]? {
            var winners: [String: Entry] = [:]
            for (offset, item) in entries.enumerated() {
                if offset.isMultiple(of: 256), isCancelled() { return nil }
                let albumID: String?
                if item.key.hasPrefix("album:") { albumID = String(item.key.dropFirst(6)) }
                else if item.key.hasPrefix("song:") { albumID = albumIDForSong(String(item.key.dropFirst(5))) }
                else { continue }
                guard let albumID else { continue }
                if item.value.isNewer(than: winners[albumID]) { winners[albumID] = item.value }
            }
            return winners.mapValues(\.categories)
        }
    }

    public var snapshot: Snapshot { Snapshot(entries: entries) }

    public func override(albumID: String) -> Set<AlbumReleaseCategory>? {
        entries["album:" + albumID]?.categories
    }

    public func override(albumID: String, songIDs: [String]) -> Set<AlbumReleaseCategory>? {
        (["album:" + albumID] + songIDs.map { "song:" + $0 })
            .compactMap { entries[$0] }.max { $1.isNewer(than: $0) }?.categories
    }

    /// 手动选过的(按专辑或按歌,新的为准),否则自动认出的 —— 后者经 `AlbumReleaseCategoryRule`,标题去掉首尾空白,
    /// 与列表、详情页显示的同一个口径(C1;以前这里另抄了一份不去空白的规则)。
    public func categories(album: Album, songs: [Song]) -> Set<AlbumReleaseCategory> {
        override(albumID: album.id, songIDs: songs.map(\.id))
            ?? AlbumReleaseCategoryRule.categories(title: album.title, releaseTypes: songs.lazy.map { $0.contentMetadata?.releaseType })
    }

    public func classifications(albums: [Album], songs: [Song]) -> [String: Set<AlbumReleaseCategory>] {
        var overrides: [String: Entry] = [:]
        var types: [String: Set<String>] = [:]
        for album in albums { overrides[album.id] = entries["album:" + album.id] }
        for song in songs {
            guard let albumID = song.albumID else { continue }
            if let entry = entries["song:" + song.id], entry.isNewer(than: overrides[albumID]) {
                overrides[albumID] = entry
            }
            if let type = song.contentMetadata?.releaseType { types[albumID, default: []].insert(type) }
        }
        return Dictionary(albums.map { album in
            (album.id, overrides[album.id]?.categories ?? AlbumReleaseCategoryRule.categories(
                title: album.title, releaseTypes: (types[album.id] ?? []).lazy.map { Optional($0) }
            ))
        }, uniquingKeysWith: { first, _ in first })
    }

    public func set(
        _ categories: Set<AlbumReleaseCategory>?,
        albumID: String,
        songIDs: [String],
        at date: Date = Date()
    ) {
        let keys = ["album:" + albumID] + songIDs.map { "song:" + $0 }
        let time = date.timeIntervalSince1970
        if let categories, !categories.isEmpty {
            let entry = Entry(categories: categories, revision: nextRevision(), updatedAt: time)
            for key in keys {
                entries[key] = entry
                cleared[key] = nil
            }
        } else {
            let revisions = Set(keys.compactMap { entries[$0]?.revision })
            let removed = entries.filter { revisions.contains($0.value.revision) }.map(\.key)
            for key in Set(removed).union(keys) {
                entries[key] = nil
                cleared[key] = time
            }
        }
        persist()
        revision &+= 1
        onLocalChange?()
    }

    private func nextRevision() -> Int {
        (entries.values.map(\.revision).max() ?? 0) + 1
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: Self.storageKey) }
        if cleared.isEmpty {
            defaults.removeObject(forKey: Self.clearedKey)
        } else if let data = try? JSONEncoder().encode(cleared) {
            defaults.set(data, forKey: Self.clearedKey)
        }
    }

    // MARK: Syncing between devices

    /// Every choice and every clearing this device knows of, with its time.
    public struct SyncDocument: Codable, Equatable, Sendable {
        public struct Item: Codable, Equatable, Sendable {
            /// Empty: the choice was cleared.
            public var categories: [AlbumReleaseCategory]
            public var updatedAt: Double

            public init(categories: [AlbumReleaseCategory], updatedAt: Double) {
                self.categories = categories
                self.updatedAt = updatedAt
            }
        }

        public var items: [String: Item]

        public init(items: [String: Item] = [:]) {
            self.items = items
        }

        /// Room left for everything else in the iCloud key-value store (1 MB in all).
        public static let byteBudget = 176 * 1024

        public static func decode(_ data: Data?) -> SyncDocument? {
            data.flatMap { try? JSONDecoder().decode(SyncDocument.self, from: $0) }
        }

        /// JSON for the cloud copy. Past the budget, song keys go first (album keys
        /// still carry every choice), then oldest album entries by `updatedAt`.
        public func encoded(byteBudget: Int = SyncDocument.byteBudget) -> Data? {
            fitting(byteBudget)?.data
        }

        /// The cloud copy to write over `remote`, or nil when it would bring nothing new. Past the
        /// budget the copy always lacks choices this device knows of. Pushing on every difference
        /// would have a device with many choices and one with few undo each other's copy forever.
        public func upload(over remote: SyncDocument?, byteBudget: Int = SyncDocument.byteBudget) -> Data? {
            guard let copy = fitting(byteBudget) else { return nil }
            let known = remote?.items ?? [:]
            let bringsNews = copy.document.items.contains { key, item in
                known[key].map { $0.updatedAt < item.updatedAt } ?? true
            }
            return bringsNews ? copy.data : nil
        }

        private func fitting(_ byteBudget: Int) -> (document: SyncDocument, data: Data)? {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            guard let data = try? encoder.encode(self) else { return nil }
            if data.count <= byteBudget { return (self, data) }
            let albumsOnly = SyncDocument(items: items.filter { $0.key.hasPrefix("album:") })
            if let trimmed = try? encoder.encode(albumsOnly), trimmed.count <= byteBudget {
                return (albumsOnly, trimmed)
            }
            let ordered = albumsOnly.items.sorted {
                $0.value.updatedAt != $1.value.updatedAt
                    ? $0.value.updatedAt > $1.value.updatedAt
                    : $0.key < $1.key
            }
            var low = 0
            var high = ordered.count
            var best: (document: SyncDocument, data: Data)?
            while low <= high {
                let mid = (low + high) / 2
                let slice = SyncDocument(items: Dictionary(uniqueKeysWithValues: ordered.prefix(mid).map { ($0.key, $0.value) }))
                if let candidate = try? encoder.encode(slice), candidate.count <= byteBudget {
                    best = (slice, candidate)
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }
            return best
        }
    }

    public var syncDocument: SyncDocument {
        var items: [String: SyncDocument.Item] = [:]
        for (key, entry) in entries {
            items[key] = SyncDocument.Item(
                categories: entry.categories.sorted { $0.rawValue < $1.rawValue },
                updatedAt: entry.updatedAt ?? 0
            )
        }
        for (key, time) in cleared where items[key] == nil {
            items[key] = SyncDocument.Item(categories: [], updatedAt: time)
        }
        return SyncDocument(items: items)
    }

    public struct MergeResult: Equatable, Sendable {
        /// Choices from the other devices changed something here.
        public var changed: Bool
        /// This device has choices the cloud copy lacks or has older ones of.
        public var needsPush: Bool
    }

    /// Takes the choices from `remote` that are later than this device's,
    /// key by key. A choice made at the same moment stays as it is here.
    @discardableResult
    public func merge(_ remote: SyncDocument, now: Date = Date()) -> MergeResult {
        func localTime(_ key: String) -> Double? {
            if let entry = entries[key] { return entry.updatedAt ?? 0 }
            return cleared[key]
        }
        var adopted: [(key: String, item: SyncDocument.Item)] = []
        for (key, item) in remote.items {
            if let local = localTime(key), local >= item.updatedAt { continue }
            adopted.append((key, item))
        }
        // One revision per choice, in the order the choices were made, so a
        // later clearing still removes every key of the same choice.
        adopted.sort { lhs, rhs in
            lhs.item.updatedAt != rhs.item.updatedAt ? lhs.item.updatedAt < rhs.item.updatedAt : lhs.key < rhs.key
        }
        var revisionByChoice: [String: Int] = [:]
        var next = nextRevision()
        for (key, item) in adopted {
            if item.categories.isEmpty {
                entries[key] = nil
                cleared[key] = item.updatedAt
                continue
            }
            let choice = "\(item.updatedAt)|" + item.categories.map(\.rawValue).sorted().joined(separator: ",")
            let assigned: Int
            if let known = revisionByChoice[choice] {
                assigned = known
            } else {
                assigned = next
                revisionByChoice[choice] = next
                next += 1
            }
            entries[key] = Entry(categories: Set(item.categories), revision: assigned, updatedAt: item.updatedAt)
            cleared[key] = nil
        }
        let horizon = now.timeIntervalSince1970 - Self.clearedRetention
        let expired = cleared.filter { $0.value < horizon }.map(\.key)
        for key in expired { cleared[key] = nil }
        let changed = !adopted.isEmpty
        if changed || !expired.isEmpty {
            persist()
        }
        if changed { revision &+= 1 }
        let local = syncDocument.items
        let needsPush = local.contains { key, item in
            guard let theirs = remote.items[key] else { return true }
            return theirs.updatedAt < item.updatedAt
        }
        return MergeResult(changed: changed, needsPush: needsPush)
    }
}
