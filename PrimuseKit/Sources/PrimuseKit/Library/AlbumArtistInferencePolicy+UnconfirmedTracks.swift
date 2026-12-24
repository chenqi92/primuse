import Foundation

extension AlbumArtistInferencePolicy {
    private struct VerdictScopeKey: Hashable {
        let sourceID: String
        let albumTitle: String
    }

    private struct VerdictScopeState {
        var count = 0
        var hasExplicitAlbumArtist = false
        var firstArtist: String?
        var hasSecondArtist = false

        /// 只有这样的组才可能被判成「定不了案」:至少两首、没人标了专辑艺术家、
        /// 至少两种写法的艺术家(归一化后不同的键一定是不同的写法)。
        var mayBeUnconfirmed: Bool { count >= 2 && !hasExplicitAlbumArtist && hasSecondArtist }

        mutating func add(albumArtistName: String?, trackArtistName: String?) {
            count += 1
            // 已经有人标了专辑艺术家的组不会再变回来,剩下的歌不必细看。
            guard !hasExplicitAlbumArtist else { return }
            let albumArtist = AlbumArtistInferencePolicy.trimmed(albumArtistName)
            let trackArtist = AlbumArtistInferencePolicy.trimmed(trackArtistName)
            if AlbumArtistInferencePolicy.isExplicit(albumArtist, beside: trackArtist) {
                hasExplicitAlbumArtist = true
                return
            }
            guard !hasSecondArtist, let artist = albumArtist ?? trackArtist else { return }
            if let firstArtist {
                if firstArtist != artist { hasSecondArtist = true }
            } else {
                firstArtist = artist
            }
        }
    }

    /// 第一遍从一行歌里读的几项,都是原样的字段。
    public struct AlbumCredit {
        let sourceID: String
        let albumTitle: String?
        let albumArtistName: String?
        let trackArtistName: String?

        public init(sourceID: String, albumTitle: String?, albumArtistName: String?, trackArtistName: String?) {
            self.sourceID = sourceID
            self.albumTitle = albumTitle
            self.albumArtistName = albumArtistName
            self.trackArtistName = trackArtistName
        }
    }

    /// 与 `unconfirmedAlbumArtistTrackIDs(for:)` 结果相同,但不需要整库的 `Track` 数组。
    ///
    /// `forEachRow` 会被调两遍,每遍按同一顺序交出同一批歌:第一遍只按 (源, 专辑名) 给每组记几个特征
    /// (组数与专辑同阶,不为每首歌留东西),第二遍只收可能定不了案的组里的歌,一组收齐就判,判完即放。
    /// 各组互不影响,组内先后不变,所以结果与整库一次判定完全一样。
    ///
    /// `forEachRow` 走完了交回 true。没走完(目录答不了、App 退到了后台要停下)交回 false,这里马上收手、交回 nil,
    /// 手里没收齐的不判:那时要的是立刻停,判出来的也用不上。
    public static func unconfirmedAlbumArtistTrackIDs<Row>(
        streaming forEachRow: ((Row) -> Void) -> Bool,
        credit: @escaping (Row) -> AlbumCredit,
        track: @escaping (Row) -> Track
    ) -> Set<String>? {
        var mostHeld = 0
        return unconfirmedAlbumArtistTrackIDs(streaming: forEachRow, credit: credit, track: track, mostHeld: &mostHeld)
    }

    /// `mostHeld`:第二遍里手上同时拿着的歌最多有多少首(每首只是 `HeldTracks.Entry`)。
    static func unconfirmedAlbumArtistTrackIDs<Row>(
        streaming forEachRow: ((Row) -> Void) -> Bool,
        credit: @escaping (Row) -> AlbumCredit,
        track: @escaping (Row) -> Track,
        mostHeld: inout Int
    ) -> Set<String>? {
        var scopes: [VerdictScopeKey: VerdictScopeState] = [:]
        let sawEverything = forEachRow { row in
            let fields = credit(row)
            guard let albumTitle = trimmed(fields.albumTitle) else { return }
            scopes[VerdictScopeKey(sourceID: fields.sourceID, albumTitle: albumTitle), default: VerdictScopeState()]
                .add(albumArtistName: fields.albumArtistName, trackArtistName: fields.trackArtistName)
        }
        guard sawEverything else { return nil }
        // 可能定不了案的组:编号,和每组有几首。
        var slots: [VerdictScopeKey: Int] = [:]
        var counts: [Int] = []
        for (key, state) in scopes where state.mayBeUnconfirmed {
            slots[key] = counts.count
            counts.append(state.count)
        }
        scopes = [:]
        guard !slots.isEmpty else { return [] }

        var result: Set<String> = []
        var keys = GroupingKeys()
        var held = HeldTracks()
        var waiting = [[HeldTracks.Entry]](repeating: [], count: counts.count)
        var holding = 0
        func judge(_ slot: Int) {
            let entries = waiting[slot]
            waiting[slot] = []
            holding -= entries.count
            guard autoreleasepool(invoking: { held.isUnconfirmed(entries, keys: &keys) }) else { return }
            for entry in entries { result.insert(entry.id) }
        }
        let finished = forEachRow { row in
            let fields = credit(row)
            guard let albumTitle = trimmed(fields.albumTitle),
                  let slot = slots[VerdictScopeKey(sourceID: fields.sourceID, albumTitle: albumTitle)] else { return }
            if waiting[slot].isEmpty { waiting[slot].reserveCapacity(counts[slot]) }
            waiting[slot].append(held.pack(track(row)))
            holding += 1
            mostHeld = max(mostHeld, holding)
            guard waiting[slot].count == counts[slot] else { return }
            judge(slot)
            // 手上一首也不剩时,记过的歌手名攒多了就丢掉重来,不让一整遍的都留着。
            if holding == 0, held.artists.count > 4_096 { (held, keys) = (HeldTracks(), GroupingKeys()) }
        }
        guard finished else { return nil }
        // 两遍之间曲库有增减时,有的组等不齐第一遍数到的数目,照手里有的判。
        for slot in waiting.indices where !waiting[slot].isEmpty { judge(slot) }
        return result
    }

    /// 两行歌在上面这个判定里读到的东西一样:换了歌词、封面、码率、风格都不必重判。
    static func readsSameCredit(_ lhs: Song, _ rhs: Song) -> Bool {
        lhs.sourceID == rhs.sourceID && lhs.filePath == rhs.filePath
            && lhs.albumTitle == rhs.albumTitle && lhs.albumArtistName == rhs.albumArtistName
            && lhs.artistName == rhs.artistName && lhs.year == rhs.year
            && lhs.discNumber == rhs.discNumber && lhs.trackNumber == rhs.trackNumber
    }

    /// 曲库目录之外的输入(`LibraryCatalog.albumCreditVerdictStamp` 的 `context`):按文件 ID 寻址的源各文件夹里
    /// 暗含的碟号,与这台设备上移除了的歌。内容相同就相同,与集合、字典的遍历次序无关。
    public static func verdictContext(
        folders: AlbumArtistFolderIndex, exclusions: some Collection<String>, sourceIdentities: [String: String]
    ) -> String {
        var parents: UInt64 = 0
        for (sourceID, parentsByPath) in folders.parentsBySource {
            // 只有带上级路径的文件夹才认得出碟号(`DiscFolderPolicy.inferredDiscNumber`),其余的不进判定。
            for (path, parent) in parentsByPath where parent.utf8.contains(UInt8(ascii: "/")) {
                parents &+= digest([sourceID, path, parent])
            }
        }
        var excluded: UInt64 = 0
        for identity in exclusions { excluded &+= digest([identity]) }
        if !exclusions.isEmpty {
            for (sourceID, identity) in sourceIdentities { excluded &+= digest([sourceID, identity]) }
        }
        return [
            folders.parentsBySource.keys.sorted().joined(separator: ","), String(parents, radix: 16),
            String(exclusions.count), String(excluded, radix: 16),
        ].joined(separator: "#")
    }

    /// FNV-1a,逐字段隔开。
    private static func digest(_ fields: [String]) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for field in fields {
            for byte in field.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01B3 }
            hash = (hash ^ 0x1F) &* 0x100_0000_01B3
        }
        return hash
    }
}
