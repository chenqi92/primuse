import Foundation
import GRDB

extension LibraryCatalog {
    /// 这些 MV 各自归到哪些曲风、哪个地区(MV 页的筛选)。依据全在曲库里:自己的标签、文件名、同一首歌、艺人的歌、文件夹;
    /// 怎么取舍见 `MusicVideoClassifier`。每次现算,不存,也不写回歌曲的流派字段 —— 歌的标签、音乐源的开关变了,
    /// 再算一遍就是新的。
    ///
    /// 只看可见的音乐,至多 `LibraryScale.maxMaterializedRows` 支。不整库扫描:同一首歌按 `song_match` 找(键刚换过、
    /// 还没验证完时可能漏几首,漏了就看艺人),艺人的歌按 `songArtistLookup` 汇总;艺人名单流式过一遍,认写法不同的同一位。
    /// 读文件名是纯计算,比查库重,放在两次读之间、不占着读连接;两次读之间歌变了,至多这一次少认几支,目录变了调用方会再算。
    public func musicVideoClassifications(
        rowids: some Collection<Int32>, file: StaticString = #fileID, line: UInt = #line
    ) throws -> [String: MusicVideoClassification] {
        let admitted = LibraryScaleGuard.admitMaterialization(count: rowids.count, file: file, line: line)
        let requested = Array(rowids.prefix(admitted))
        guard !requested.isEmpty else { return [:] }
        var run = MusicVideoClassificationRun(videos: try reader.read { db in try MusicVideoClassificationRun.rows(requested, in: db) })
        try reader.read { db in
            try run.findSameSongs(in: db)
            try run.profileArtists(in: db)
        }
        return run.classifications()
    }
}

/// 一次归类的中间结果。与要归类的 MV 支数同阶,用完即丢。
private struct MusicVideoClassificationRun {
    struct VideoRow: Sendable {
        let rowid: Int32
        let id: String
        let title: String
        let artist: String?
        let genre: String?
        let isUserEdited: Bool
        let fileName: String
        let path: String
        let sourceID: String
    }

    private struct Video: Sendable {
        let rowid: Int32
        let id: String
        var evidence = MusicVideoEvidence()
        /// 文件名、文件夹里可能的艺人名,一组是同一位的几种写法;写明了的在前,猜的在后。
        var artistGroups: [[String]] = []
        var namesArtist = false
        /// 几条读法:歌名的匹配键与艺人的归一写法。
        var readings: [(titleKeys: [String], artistTokens: Set<String>)] = []
        /// 还要不要到曲库里找依据。
        var needsLibrary = false
        /// 歌曲行上有没有可用的艺人。
        var hasArtist = false
        /// 认出来的同一首歌(至多 `sameSongLimit` 首)。
        var sameSongRowids: [Int32] = []
    }

    /// 一个歌名键上等着认的 MV:艺人有一个对得上就是同一首歌。
    private struct Wanted {
        let video: Int
        let artistTokens: Set<String>
    }

    private var videos: [Video]
    private var meanings: [String: MusicGenreMeaning] = [:]

    private static let sameSongLimit = 6
    private static let otherSpellingLimit = 3
    private static let visibleMusic = "+s.kind = 0 AND +s.sourceKey NOT IN (SELECT key FROM source WHERE enabled = 0)"

    private mutating func meaning(ofTag genre: String?) -> MusicGenreMeaning {
        guard let genre, !genre.isEmpty else { return .none }
        if let known = meanings[genre] { return known }
        let meaning = MusicGenreVocabulary.meaning(ofTag: genre)
        meanings[genre] = meaning
        return meaning
    }

    // MARK: 这些 MV 自己的依据

    static func rows(_ rowids: [Int32], in db: Database) throws -> [VideoRow] {
        var result: [VideoRow] = []
        result.reserveCapacity(rowids.count)
        for chunk in LibraryCatalog.chunks(of: rowids) {
            let rows = try Row.fetchCursor(db, sql: """
                SELECT s.rowid, s.id, s.title, s.artistName, s.genre, s.flags, s.fileNameKey, s.filePath, src.id
                FROM song s JOIN source src ON src.key = s.sourceKey
                WHERE s.rowid IN (\(LibraryCatalog.placeholders(chunk.count)))
                """, arguments: StatementArguments(chunk.map(Int64.init)))
            while let row = try rows.next() {
                let flags: Int = row[5]
                result.append(VideoRow(
                    rowid: try LibraryCatalog.rowid32(row[0]), id: row[1], title: row[2], artist: row[3], genre: row[4],
                    isUserEdited: flags & LibraryCatalogSongFlags.userEdited != 0, fileName: row[6], path: row[7], sourceID: row[8]
                ))
            }
        }
        return result
    }

    init(videos rows: [VideoRow]) {
        videos = ParallelSlots<Video>.map(count: rows.count) { range, output in
            var tokens: [String: [String]] = [:]
            var keys: [String: String] = [:]
            for index in range {
                output.set(index, Self.video(rows[index], tokens: &tokens, keys: &keys))
            }
        }
    }

    /// 繁简、全半角的归一不便宜,同一片里算过的记下来(`tokens` 按艺人写法,`keys` 按歌名)。
    private static func video(_ row: VideoRow, tokens: inout [String: [String]], keys: inout [String: String]) -> Video {
        var video = Video(rowid: row.rowid, id: row.id)
        video.evidence.tag = MusicGenreVocabulary.meaning(ofTag: row.genre)
        video.evidence.isUserEdited = row.isUserEdited
        guard !MusicVideoClassifier.isSettled(tag: video.evidence.tag, isUserEdited: row.isUserEdited) else { return video }
        let folders = folders(ofPath: row.path, sourceID: row.sourceID)
        let clues = MusicVideoNameReader.clues(fileName: row.fileName, title: row.title, artist: row.artist, folders: folders)
        video.needsLibrary = true
        video.hasArtist = row.artist.map { !$0.isEmpty && !PlaceholderArtistPolicy.isPlaceholder($0) } ?? false
        video.artistGroups = clues.artistGroups + clues.guessedArtists.map { [$0] }
        video.namesArtist = !clues.artistGroups.isEmpty
        video.evidence.note = clues.note
        video.evidence.text = clues.text
        video.evidence.folders = folders.compactMap { MusicGenreVocabulary.meaning(ofLabel: $0) }
        for reading in clues.readings {
            var artists = Set<String>()
            for artist in reading.artists {
                let known = tokens[artist] ?? ExternalTrackMatchPolicy.artistTokens(artist)
                tokens[artist] = known
                artists.formUnion(known)
            }
            guard !artists.isEmpty else { continue }
            let titles = reading.titles.map { title in
                let key = keys[title] ?? LibraryCatalogDerivedFields.matchKey(forTitle: title)
                keys[title] = key
                return key
            }
            video.readings.append((Array(Set(titles).subtracting([""])), artists))
        }
        return video
    }

    /// 所在的文件夹名,近的在前,至多四层。网盘那种只给条目 id 的路径里没有可用的名字,读出来也认不成任何东西。
    private static func folders(ofPath path: String, sourceID: String) -> [String] {
        guard let shown = SongPathPresentationPolicy.displayPath(filePath: path, sourceID: sourceID) else { return [] }
        return shown.split(separator: "/").dropLast().suffix(4).reversed().map(String.init)
    }

    // MARK: 曲库里的同一首歌

    /// 歌名主体相同、艺人有交集就算同一首:归类只借它的曲风,现场版、MV 的片头片尾让时长对不上也不要紧。
    mutating func findSameSongs(in db: Database) throws {
        var wanted: [String: [Wanted]] = [:]
        for index in videos.indices {
            for reading in videos[index].readings {
                for key in reading.titleKeys { wanted[key, default: []].append(Wanted(video: index, artistTokens: reading.artistTokens)) }
            }
            videos[index].readings = []
        }
        var tokens: [String: [String]] = [:]
        for chunk in LibraryCatalog.chunks(of: wanted.keys.sorted()) {
            let rows = try Row.fetchCursor(db, sql: """
                SELECT s.rowid, s.matchKey, s.artistName, s.genre FROM song s
                WHERE s.matchKey IN (\(LibraryCatalog.placeholders(chunk.count))) AND s.artistName IS NOT NULL AND \(Self.visibleMusic)
                """, arguments: StatementArguments(Array(chunk)))
            while let row = try rows.next() {
                let rowid = try LibraryCatalog.rowid32(row[0])
                let artist: String = row[2]
                let candidate = tokens[artist] ?? ExternalTrackMatchPolicy.artistTokens(artist)
                tokens[artist] = candidate
                guard !candidate.isEmpty else { continue }
                let key: String = row[1]
                for entry in wanted[key] ?? [] where candidate.contains(where: entry.artistTokens.contains) {
                    let found = videos[entry.video]
                    guard found.rowid != rowid, found.sameSongRowids.count < Self.sameSongLimit,
                          !found.sameSongRowids.contains(rowid) else { continue }
                    videos[entry.video].sameSongRowids.append(rowid)
                    let meaning = meaning(ofTag: row[3])
                    if !meaning.isEmpty { videos[entry.video].evidence.sameSongs.append(meaning) }
                }
            }
        }
    }

    // MARK: 艺人的歌

    mutating func profileArtists(in db: Database) throws {
        let pending = videos.indices.filter { index in
            guard videos[index].needsLibrary else { return false }
            let found = MusicVideoClassifier.classify(videos[index].evidence)
            // 只认出了笼统的流行、或者地区只靠文字猜的,还要看艺人。
            return found.styles.isEmpty || found.styles == [.pop] || found.region == nil || found.regionEvidence == .script
        }
        guard !pending.isEmpty else { return }

        // 这支 MV 自己署的艺人、同一首歌的艺人,直接用曲库里拆好的署名。
        var credited = Set<Int32>()
        for index in pending {
            if videos[index].hasArtist { credited.insert(videos[index].rowid) }
            credited.formUnion(videos[index].sameSongRowids)
        }
        var refsByRowid: [Int32: [Int64]] = [:]
        for chunk in LibraryCatalog.chunks(of: credited.sorted()) {
            let rows = try Row.fetchCursor(db, sql: """
                SELECT songRowid, artistRef FROM songArtistLookup
                WHERE songRowid IN (\(LibraryCatalog.placeholders(chunk.count))) ORDER BY songRowid, artistRef
                """, arguments: StatementArguments(chunk.map(Int64.init)))
            while let row = try rows.next() { refsByRowid[try LibraryCatalog.rowid32(row[0]), default: []].append(row[1]) }
        }

        // 文件名、文件夹里可能的艺人名。
        var names = Set<String>()
        for index in pending { names.formUnion(videos[index].artistGroups.joined()) }
        let sameName = try Self.artistRefs(named: names, in: db)
        let otherSpellings = try Self.artistRefs(spelledLike: names, in: db)

        var candidates: [Int: [[Int64]]] = [:]
        for index in pending {
            let video = videos[index]
            candidates[index] = [video.hasArtist ? refsByRowid[video.rowid] ?? [] : [], video.sameSongRowids.flatMap { refsByRowid[$0] ?? [] }]
                + video.artistGroups.map { $0.flatMap { (sameName[$0] ?? []) + (otherSpellings[$0] ?? []) } }
        }
        let profiles = try profiles(of: Set(candidates.values.joined().joined()).sorted(), in: db)
        for (index, groups) in candidates { videos[index].evidence.artist = Self.artist(in: groups, profiles: profiles) }
    }

    /// 头一组在曲库里有歌的就是这支 MV 的艺人,后面几组里认出同一位的并进来,别的不看:那多半是歌名和另一位艺人重名。
    private static func artist(in groups: [[Int64]], profiles: [Int64: MusicVideoArtistProfile]) -> MusicVideoArtistProfile? {
        var chosen = Set<Int64>()
        for group in groups {
            let known = group.filter { profiles[$0]?.isKnown == true }
            if chosen.isEmpty || !chosen.isDisjoint(with: known) { chosen.formUnion(known) }
        }
        var result: MusicVideoArtistProfile?
        for profile in chosen.compactMap({ profiles[$0] }) {
            if result == nil { result = profile } else { result?.merge(profile) }
        }
        return result
    }

    /// 就叫这个名字的艺人,按名字的 id 点查,繁简各找一遍。
    private static func artistRefs(named names: Set<String>, in db: Database) throws -> [String: [Int64]] {
        var namesByID: [String: [String]] = [:]
        for name in names {
            for id in artistIDs(named: name) { namesByID[id, default: []].append(name) }
        }
        var result: [String: [Int64]] = [:]
        for chunk in LibraryCatalog.chunks(of: namesByID.keys.sorted()) {
            let rows = try Row.fetchCursor(
                db, sql: "SELECT id, ref FROM artistRef WHERE id IN (\(LibraryCatalog.placeholders(chunk.count)))",
                arguments: StatementArguments(Array(chunk))
            )
            while let row = try rows.next() {
                for name in namesByID[row[0]] ?? [] { result[name, default: []].append(row[1]) }
            }
        }
        return result
    }

    /// 写法不同的同一位艺人(「陳試聲」「陈试声 (Sean Tester)」「T.G.M.陈试声」「陈试声&林小测」):把曲库里的艺人名流式过一遍,
    /// 按归一的写法认,只留对上的。整个名字对得上的在前,再按歌多少排。
    private static func artistRefs(spelledLike names: Set<String>, in db: Database) throws -> [String: [Int64]] {
        var keys = MusicVideoArtistKeys()
        var namesByKey: [String: [String]] = [:]
        for name in names {
            if let key = keys.searchKey(for: name) { namesByKey[key, default: []].append(name) }
        }
        guard !namesByKey.isEmpty else { return [:] }
        var found: [String: [(ref: Int64, isWhole: Bool, songCount: Int)]] = [:]
        let rows = try Row.fetchCursor(db, sql: "SELECT key, name, songCount FROM artist")
        while let row = try rows.next() {
            let (whole, parts) = keys.keys(of: row[1])
            if namesByKey[whole] != nil { found[whole, default: []].append((row[0], true, row[2])) }
            for part in parts where namesByKey[part] != nil { found[part, default: []].append((row[0], false, row[2])) }
        }
        var result: [String: [Int64]] = [:]
        for (key, artists) in found {
            let refs = artists.sorted { ($0.isWhole ? 0 : 1, -$0.songCount, $0.ref) < ($1.isWhole ? 0 : 1, -$1.songCount, $1.ref) }
                .prefix(otherSpellingLimit).map(\.ref)
            for name in namesByKey[key] ?? [] { result[name] = refs }
        }
        return result
    }

    /// 歌名的文字按字符范围在语句里数,不把艺人的歌名都取出来。「の」不算假名:中文歌名也拿它当装饰。
    /// 独立的 MV 只算它的流派标签:歌名常是整个文件名,看不出艺人唱的是哪种语言。
    private mutating func profiles(of refs: [Int64], in db: Database) throws -> [Int64: MusicVideoArtistProfile] {
        let isSong = "(s.flags & \(LibraryCatalogSongFlags.standaloneMusicVideo)) = 0"
        var result: [Int64: MusicVideoArtistProfile] = [:]
        for chunk in LibraryCatalog.chunks(of: refs) {
            let rows = try Row.fetchCursor(db, sql: """
                SELECT l.artistRef, s.genre, count(*), total(\(isSong)),
                       total(\(isSong) AND s.title GLOB '*[ぁ-ねは-ゖァ-ヺ]*'),
                       total(\(isSong) AND s.title GLOB '*[가-힣]*'),
                       total(\(isSong) AND s.title GLOB '*[一-鿿]*'),
                       total(\(isSong) AND s.title NOT GLOB '*[^ -ÿ‐-⁞]*' AND s.title GLOB '*[A-Za-z]*')
                FROM songArtistLookup l JOIN song s ON s.rowid = l.songRowid
                WHERE l.artistRef IN (\(LibraryCatalog.placeholders(chunk.count))) AND \(Self.visibleMusic)
                GROUP BY l.artistRef, s.genre
                """, arguments: StatementArguments(Array(chunk)))
            while let row = try rows.next() {
                func count(_ column: Int) -> Int { Int(row[column] as Double) }
                var profile = result[row[0]] ?? MusicVideoArtistProfile()
                let genre: String? = row[1]
                let meaning = meaning(ofTag: genre)
                profile.add(meaning, count: row[2])
                if meaning.styles.isEmpty, let genre, Self.saysSomething(genre) { profile.addUnreadGenre(count: row[2]) }
                profile.addTitles(count(3), kana: count(4), hangul: count(5), han: count(6), western: count(7))
                result[row[0]] = profile
            }
        }
        return result
    }

    /// 「Music」「Other」「未知」不算写了流派。
    private static func saysSomething(_ genre: String) -> Bool {
        !MusicGenreVocabulary.label(genre).isFiller && !TagCleanupPolicy.isPlaceholder(genre) && genre.lowercased() != "other"
    }

    private static func artistIDs(named name: String) -> [String] {
        var spellings = [name]
        if name.unicodeScalars.contains(where: MusicVideoScript.isHan) {
            for transform in ["Traditional-Simplified", "Simplified-Traditional"] {
                if let spelling = name.applyingTransform(StringTransform(transform), reverse: false), !spellings.contains(spelling) {
                    spellings.append(spelling)
                }
            }
        }
        return spellings.map { LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey($0)) }
    }

    func classifications() -> [String: MusicVideoClassification] {
        Dictionary(videos.map { video in
            var result = MusicVideoClassifier.classify(video.evidence)
            if result.styles.isEmpty { result.styleGap = Self.styleGap(video) }
            return (video.id, result)
        }, uniquingKeysWith: { first, _ in first })
    }

    private static func styleGap(_ video: Video) -> MusicVideoClassification.StyleGap {
        guard let artist = video.evidence.artist else {
            return video.hasArtist || video.namesArtist ? .unknownArtist : .unnamedArtist
        }
        return artist.hasReadGenres ? .mixed : (artist.unreadGenreCount > 0 ? .unreadGenre : .untagged)
    }
}
