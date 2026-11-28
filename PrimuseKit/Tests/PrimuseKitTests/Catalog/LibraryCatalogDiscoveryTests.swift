import Foundation
import Testing
@testable import PrimuseKit

/// R1:推荐引擎的特征表从目录流式建(`discoveryFeatureColumns`)与按内存里那份音乐列表建的逐列相同 —— 同样的歌、同样的
/// 先后、同样的键与归属、同样的标志位(含冷启动看的原样字段非空)。随机曲库,含停用的源、不能播的歌、只有空白的写法。
@Suite("Discovery feature table from the catalog", .serialized)
struct LibraryCatalogDiscoveryTests {
    /// 一张表逐行逐列写成文字(比对用)。
    static func picture(_ table: DiscoveryFeatureTable) -> [String] {
        var rows: [String] = []
        rows.reserveCapacity(table.count + 2)
        for position in 0..<table.count {
            rows.append([
                table.ids[position], table.titles[position], "\(table.dateAdded[position].timeIntervalSinceReferenceDate)",
                "\(table.duration[position].bitPattern)", "\(table.year[position].map(String.init) ?? "-")",
                "\(table.artistIdentity[position])", "\(table.albumIdentity[position])", "\(table.albumID[position])",
                "\(table.albumTitle[position])", "\(table.artistID[position])", "\(table.artistName[position])",
                "\(table.genre[position])", "\(table.folder[position])", "\(table.source[position])",
                "\(table.playable[position])", "\(table.hasCoverArt[position])", "\(table.hasArtistName[position])",
                "\(table.hasAlbumTitle[position])", "\(table.hasGenre[position])",
            ].joined(separator: "|"))
        }
        rows.append(table.textKeys.entries.map { "\($0.text)=\($0.key)" }.joined(separator: ","))
        rows.append(table.sourceKeys.entries.map { "\($0.text)=\($0.key)" }.joined(separator: ","))
        return rows
    }

    @Test("The streamed columns equal the columns of the visible music list", arguments: [UInt64(3), 29, 71])
    func streamedEqualsInMemory(seed: UInt64) throws {
        for disabled in [Set<String>(), ["src-nas", "primuse.appleMusic.system"]] {
            let temporary = try LibraryCatalogDashboardQueriesTests.makeCatalog(seed: seed, disabled: disabled)
            let catalog = temporary.catalog
            var music = try LibraryCatalogDashboardQueriesTests.visibleMusic(catalog)
            #expect(music.count > 50, "seed \(seed): the fixture needs music")
            // 只有空白的艺人、专辑、风格:折叠成键时为空,原样却不空(冷启动按原样计分)。
            for index in stride(from: 0, to: music.count, by: 7) {
                music[index].artistName = "  "
                music[index].albumTitle = index.isMultiple(of: 2) ? " " : nil
                music[index].genre = index.isMultiple(of: 3) ? "\t" : ""
            }
            try catalog.apply(upserts: music)
            let reference = try #require(DiscoveryFeatureColumns(songs: LibraryCatalogDashboardQueriesTests.visibleMusic(catalog)))
            let streamed = try #require(try catalog.discoveryFeatureColumns())
            #expect(streamed.revision == (try catalog.revision()), "the revision of the version it read")
            let left = try reference.makeTable()
            let right = try streamed.columns.makeTable()
            #expect(left.count == music.count)
            #expect(left.byteCount == right.byteCount, "seed \(seed) disabled \(disabled.sorted())")
            let expected = Self.picture(left)
            let actual = Self.picture(right)
            #expect(expected == actual, "seed \(seed) disabled \(disabled.sorted())")
            // 只有空白的写法:键是空的,原样的标志是「非空」。
            if let position = (0..<right.count).first(where: { right.ids[$0] == music[0].id }) {
                #expect(right.artistName[position] == DiscoveryFeatureTable.noKey)
                #expect(right.hasArtistName[position])
            }
        }
    }

    @Test("A cancelled build gives nothing, not a partial table")
    func cancelledBuild() throws {
        let temporary = try LibraryCatalogDashboardQueriesTests.makeCatalog(seed: 11, disabled: [])
        var checks = 0
        let built = try temporary.catalog.discoveryFeatureColumns {
            checks += 1
            return checks > 0
        }
        #expect(built == nil)
    }

    @Test("Streaming the columns one song at a time builds the same table as the list initializer")
    func appendEqualsListInitializer() throws {
        var rng = CatalogTestRandom(seed: 5)
        let songs = (0..<700).map { CatalogSongFactory.randomSong(&rng, index: $0, exotic: false) }
        let listed = try #require(DiscoveryFeatureColumns(songs: songs))
        var appended = DiscoveryFeatureColumns()
        for song in songs { appended.append(song) }
        appended.finish()
        #expect(Self.picture(try listed.makeTable()) == Self.picture(try appended.makeTable()))
        // 原样字段非空的三个标志与 `?.isEmpty == false` 一一对应。
        let table = try appended.makeTable()
        for (position, song) in songs.enumerated() {
            #expect(table.hasArtistName[position] == (song.artistName?.isEmpty == false))
            #expect(table.hasAlbumTitle[position] == (song.albumTitle?.isEmpty == false))
            #expect(table.hasGenre[position] == (song.genre?.isEmpty == false))
            #expect(table.hasCoverArt[position] == (song.coverArtFileName?.isEmpty == false))
            #expect(table.year[position] == song.year)
        }
    }
}
