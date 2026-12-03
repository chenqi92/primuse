import Foundation
import Testing
@testable import PrimuseKit

/// 歌曲页换升降序:降序取出的顺序正好是升序倒过来,目录与比较器两条路都是;字母条上有歌的字母相同、先后相反,
/// 每个字母指向同一段歌在倒过来的列表里的开头。两处有意的例外各自钉住:缺值总排在最后(缺值那一段自己也倒过来),
/// 专辑排序只倒专辑的先后、专辑里永远按碟号曲号。
@Suite("Library catalog sort direction", .serialized)
struct LibraryCatalogSortDirectionTests {
    /// 这种排序的键可以缺(缺值不随方向,总在最后)。
    static func allowsMissing(_ criterion: LibrarySongSortCriterion) -> Bool {
        switch criterion {
        case .genre, .sourceDate, .serverPlayCount, .year, .bitRate, .bitDepth: return true
        case .title, .fileName, .artist, .album, .dateAdded, .format, .duration, .playCount, .source, .downloaded: return false
        }
    }

    static func isMissing(_ song: Song, for criterion: LibrarySongSortCriterion) -> Bool {
        switch criterion {
        case .genre: return LibraryCatalogSchema.sortGenre(song.genre) == nil
        case .sourceDate: return song.lastModified == nil
        case .serverPlayCount: return song.serverPlayCount == nil
        case .year: return song.year == nil
        case .bitRate: return song.bitRate == nil
        case .bitDepth: return song.bitDepth == nil
        case .title, .fileName, .artist, .album, .dateAdded, .format, .duration, .playCount, .source, .downloaded: return false
        }
    }

    /// 升序那一份换了方向应当是什么样:有值的一段倒过来在前,缺值的一段倒过来在后(键不会缺的就是整份倒过来)。
    static func mirrored(_ ascending: [String], criterion: LibrarySongSortCriterion, songs: [String: Song]) -> [String] {
        guard allowsMissing(criterion) else { return ascending.reversed() }
        let known = ascending.filter { songs[$0].map { !isMissing($0, for: criterion) } ?? false }
        let missing = ascending.filter { songs[$0].map { isMissing($0, for: criterion) } ?? true }
        return known.reversed() + missing.reversed()
    }

    /// 升序的字母条换了方向后每个有歌的字母应当指向第几行:那一段 [起点, 终点) 倒过来以后从 `count - 终点` 开始。
    static func mirroredSectionStarts(_ ascending: [SongListSectionIndexEntry], count: Int) -> [String: Int] {
        let available = ascending.filter(\.isAvailable).sorted { $0.rowOffset < $1.rowOffset }
        var starts: [String: Int] = [:]
        for (position, entry) in available.enumerated() {
            let end = position + 1 < available.count ? available[position + 1].rowOffset : count
            starts[entry.label] = count - end
        }
        return starts
    }

    static func sectionStarts(_ entries: [SongListSectionIndexEntry]) -> [String: Int] {
        Dictionary(entries.filter(\.isAvailable).map { ($0.label, $0.rowOffset) }, uniquingKeysWith: { first, _ in first })
    }

    @Test("Descending is the ascending list reversed for every criterion except the album order", arguments: [UInt64(7), 99, 2_026])
    func descendingMirrorsAscending(seed: UInt64) throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: seed, count: 600)
        let catalog = fixture.temporary.catalog
        let songsByID = Dictionary(uniqueKeysWithValues: fixture.songs.map { ($0.id, $0) })
        var idByRowid: [Int32: String] = [:]
        for (song, rowid) in zip(fixture.songs, try catalog.rowids(forIDs: fixture.songs.map(\.id))) {
            idByRowid[try #require(rowid)] = song.id
        }
        var sawLargeTieGroup = false
        for criterion in LibrarySongSortCriterion.allCases where criterion != .album {
            let ascendingOrder = LibrarySongSortOrder.defaultOrder(for: criterion).isAscending
                ? LibrarySongSortOrder.defaultOrder(for: criterion)
                : LibrarySongSortOrder.defaultOrder(for: criterion).reversed
            let descendingOrder = ascendingOrder.reversed
            #expect(ascendingOrder.isAscending && !descendingOrder.isAscending)

            let up = try catalog.songRowList(order: ascendingOrder, scope: .everything)
            let down = try catalog.songRowList(order: descendingOrder, scope: .everything)
            let upIDs = up.rowids.map { idByRowid[$0] ?? "?" }
            let downIDs = down.rowids.map { idByRowid[$0] ?? "?" }
            #expect(upIDs.count == fixture.songs.count)
            #expect(downIDs == Self.mirrored(upIDs, criterion: criterion, songs: songsByID), "seed \(seed) \(criterion)")

            // 比较器那条路(歌曲模型在内存里、歌单、文件夹)给出同样的两份。
            let memoryUp = SongListSnapshotBuilder.build(songs: fixture.songs, order: ascendingOrder, sortValues: fixture.sortValues)
            let memoryDown = SongListSnapshotBuilder.build(songs: fixture.songs, order: descendingOrder, sortValues: fixture.sortValues)
            #expect(memoryUp.orderedSongIDs == upIDs, "seed \(seed) \(criterion)")
            #expect(memoryDown.orderedSongIDs == downIDs, "seed \(seed) \(criterion)")

            // 字母条:有歌的字母一样,先后相反,各自指向倒过来以后那一段的开头。
            #expect(down.sections == memoryDown.sectionIndexEntries, "seed \(seed) \(criterion)")
            let upLetters = up.sections.filter { $0.isAvailable && $0.label != "#" }.map(\.label)
            let downLetters = down.sections.filter { $0.isAvailable && $0.label != "#" }.map(\.label)
            #expect(downLetters == upLetters.reversed(), "seed \(seed) \(criterion)")
            // 标题、格式的每个字母是连着的一段(按读音键、格式名次排):倒过来以后从 `总数 - 段尾` 开始。
            if criterion == .title || criterion == .format {
                #expect(Self.sectionStarts(down.sections) == Self.mirroredSectionStarts(up.sections, count: upIDs.count),
                        "seed \(seed) \(criterion)")
            }

            // 有一大段键相同的(没下载的歌):以前换方向时这一段原样不动。
            if criterion == .downloaded {
                let downloaded = fixture.sortValues.downloadedSongIDs
                let run = upIDs.prefix { !downloaded.contains($0) }.count
                if run > 20 {
                    sawLargeTieGroup = true
                    #expect(Array(downIDs.suffix(run)) == Array(upIDs.prefix(run)).reversed())
                }
            }
        }
        #expect(sawLargeTieGroup)
    }

    @Test("Album order reverses whole albums and keeps disc and track order inside each album")
    func albumDirection() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 515, count: 500)
        let catalog = fixture.temporary.catalog
        var idByRowid: [Int32: String] = [:]
        for (song, rowid) in zip(fixture.songs, try catalog.rowids(forIDs: fixture.songs.map(\.id))) {
            idByRowid[try #require(rowid)] = song.id
        }
        let songsByID = Dictionary(uniqueKeysWithValues: fixture.songs.map { ($0.id, $0) })
        let up = try catalog.songRowList(order: .album, scope: .everything)
        let down = try catalog.songRowList(order: .albumDescending, scope: .everything)
        let upIDs = up.rowids.map { idByRowid[$0] ?? "?" }
        let downIDs = down.rowids.map { idByRowid[$0] ?? "?" }
        // 一张专辑:标题按 `localizedCompare` 相同、专辑 id 相同的连续一段。
        func albums(_ ids: [String]) -> [[String]] {
            var groups: [[String]] = []
            for id in ids {
                let song = songsByID[id]
                if let previous = groups.last?.last.flatMap({ songsByID[$0] }), let song,
                   (previous.albumTitle ?? "").localizedCompare(song.albumTitle ?? "") == .orderedSame,
                   (previous.albumID ?? "") == (song.albumID ?? "") {
                    groups[groups.count - 1].append(id)
                } else {
                    groups.append([id])
                }
            }
            return groups
        }
        let upAlbums = albums(upIDs)
        #expect(upAlbums.count > 20)
        #expect(albums(downIDs) == upAlbums.reversed())
        let upLetters = up.sections.filter { $0.isAvailable && $0.label != "#" }.map(\.label)
        #expect(down.sections.filter { $0.isAvailable && $0.label != "#" }.map(\.label) == upLetters.reversed())
        #expect(downIDs == SongListSnapshotBuilder.build(
            songs: fixture.songs, order: .albumDescending, sortValues: fixture.sortValues
        ).orderedSongIDs)
    }

    @Test("Play counts given by the page: descending is the ascending list reversed, unplayed songs included")
    func playCountsDirection() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 61, count: 400)
        let catalog = fixture.temporary.catalog
        let counts = fixture.sortValues.playCountsBySongID
        let up = try catalog.songRowList(playCounts: counts, ascending: true, scope: .everything)
        let down = try catalog.songRowList(playCounts: counts, ascending: false, scope: .everything)
        #expect(up.rowids.count == fixture.songs.count)
        #expect(Array(down.rowids) == Array(up.rowids.reversed()))
        let upIDs = try catalog.songIDs(atRowids: Array(up.rowids)).map { $0 ?? "?" }
        let downIDs = try catalog.songIDs(atRowids: Array(down.rowids)).map { $0 ?? "?" }
        let values = SongListSortValues(playCountsBySongID: counts)
        #expect(upIDs == SongListSnapshotBuilder.build(songs: fixture.songs, order: .playCount, sortValues: values).orderedSongIDs)
        #expect(downIDs == SongListSnapshotBuilder.build(songs: fixture.songs, order: .playCountDescending, sortValues: values).orderedSongIDs)
    }

    @Test("Folder rows follow a descending title or file-name sort inside each kind and stay put otherwise")
    func folderRowsFollowNameDirection() {
        func node(_ name: String, _ kind: LibraryFolderNodeKind) -> LibraryFolderNode {
            LibraryFolderNode(
                id: LibraryFolderNodeID(sourceID: "s", kind: kind, normalizedRelativePath: name),
                parentID: nil, sourceID: "s", kind: kind, displayName: name,
                directSongCount: 1, descendantSongCount: 1, childNodeCount: 0
            )
        }
        let nodes = [node("A", .folder), node("B", .folder), node("C", .folder), node("Mix", .playlist),
                     node("Tops", .playlist), node("u", .uncategorized)]
        let names = { (list: [LibraryFolderNode]) in list.compactMap(\.displayName) }
        #expect(names(LibrarySongListFolderOrder.childNodes(nodes, listOrder: .titleDescending))
            == ["C", "B", "A", "Tops", "Mix", "u"])
        #expect(names(LibrarySongListFolderOrder.childNodes(nodes, listOrder: .fileNameDescending))
            == ["C", "B", "A", "Tops", "Mix", "u"])
        for order in [LibrarySongSortOrder?.none, .title, .fileName, .dateAdded, .artistDescending, .durationDescending] {
            #expect(names(LibrarySongListFolderOrder.childNodes(nodes, listOrder: order)) == names(nodes), "\(String(describing: order))")
        }
    }
}
