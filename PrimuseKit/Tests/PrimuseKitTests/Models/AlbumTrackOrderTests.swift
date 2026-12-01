import Foundation
import Testing
@testable import PrimuseKit

@Suite("Album track order")
struct AlbumTrackOrderTests {
    @Test("Finish each disc before starting the next, including mixed formats")
    func repeatedTrackNumbersAcrossFiveDiscs() {
        let expected: [Song] = (1...5).flatMap { disc -> [Song] in
            (1...3).map { (track: Int) in
                song("\(disc)-\(track)", disc: disc, track: track,
                     format: disc == 5 ? .mp3 : .flac)
            }
        }
        let interleaved: [Song] = (1...3).flatMap { track in
            Array(expected.filter { $0.trackNumber == track }.reversed())
        }

        #expect(AlbumTrackOrder.sorted(interleaved).map(\.id) == expected.map(\.id))
        #expect(AlbumTrackOrder.sorted(Array(expected.reversed())).map(\.id) == expected.map(\.id))
    }

    @Test("Untagged and invalid disc numbers belong to disc one")
    func missingDiscNumbersDoNotSplitTheFirstDisc() {
        let input = [
            song("2-1", disc: 2, track: 1),
            song("1-4", disc: -1, track: 4),
            song("1-3", disc: 1, track: 3),
            song("1-2", disc: 0, track: 2),
            song("1-1", disc: nil, track: 1),
        ]

        #expect(AlbumTrackOrder.sorted(input).map(\.id) == ["1-1", "1-2", "1-3", "1-4", "2-1"])
        #expect(AlbumTrackOrder.sorted(input).map(AlbumTrackOrder.discNumber(for:)) == [1, 1, 1, 1, 2])
    }

    @Test("Missing or invalid track numbers follow numbered tracks within their disc")
    func unknownTrackNumbersStayOnTheirDisc() {
        let input = [
            song("missing", disc: 1, track: nil, title: "C"),
            song("2-1", disc: 2, track: 1),
            song("zero", disc: 1, track: 0, title: "A"),
            song("negative", disc: 1, track: -1, title: "B"),
            song("1-3", disc: 1, track: 3),
        ]

        #expect(AlbumTrackOrder.sorted(input).map(\.id) == ["1-3", "zero", "negative", "missing", "2-1"])
    }

    @Test("Duplicate tags have a stable natural-title and identity tie-breaker")
    func duplicateTagsDoNotDependOnScanOrder() {
        let input = [
            song("z", disc: 1, track: 1, title: "Take 10"),
            song("b", disc: 1, track: 1, title: "Take 2"),
            song("a", disc: 1, track: 1, title: "Take 2"),
        ]

        #expect(AlbumTrackOrder.sorted(input).map(\.id) == ["a", "b", "z"])
        #expect(AlbumTrackOrder.sorted(Array(input.reversed())).map(\.id) == ["a", "b", "z"])
    }

    @Test("A single disc keeps numeric order and sparse disc tags are preserved")
    func singleAndSparseDiscs() {
        let single = [10, 2, 1].map { (track: Int) in song("\(track)", disc: nil, track: track) }
        #expect(AlbumTrackOrder.sorted(single).map(\.id) == ["1", "2", "10"])
        let sparse = [song("4", disc: 4, track: 1), song("2", disc: 2, track: 1)]
        #expect(AlbumTrackOrder.sorted(sparse).map(\.discNumber) == [2, 4])
        #expect(AlbumTrackOrder.sorted([]).isEmpty)
    }

    @Test("Songs without a track tag follow the number their file names start with")
    func untaggedTracksUseFileNameNumbers() {
        let input = [
            song("b", disc: nil, track: nil, title: "Blue", path: "/Album/02 Blue.flac"),
            song("c", disc: nil, track: 3, title: "Always"),
            song("a", disc: nil, track: nil, title: "Zebra", path: "/Album/01. Zebra.flac"),
            song("d", disc: nil, track: nil, title: "Bonus", path: "/Album/Bonus.flac"),
            song("e", disc: nil, track: nil, title: "Coda", path: "/Album/1-10 Coda.flac"),
        ]
        #expect(AlbumTrackOrder.sorted(input).map(\.id) == ["a", "b", "c", "e", "d"])
        #expect(input.sorted(by: AlbumTrackOrder.isOrderedBefore).map(\.id) == ["a", "b", "c", "e", "d"])
    }

    @Test("File name track numbers", arguments: [
        ("03 Title.flac", 3), ("03. Title.flac", 3), ("03-Title.flac", 3), ("3_Title.flac", 3),
        ("1-03 Title.flac", 3), ("2.11 Title.flac", 11), ("07.flac", 7), ("/A/12 B/05 C.mp3", 5),
        ("(01) Title.flac", nil), ("1999 Title.flac", nil), ("4ever.flac", nil), ("00 Intro.flac", nil),
        ("Title 03.flac", nil), ("", nil),
    ] as [(String, Int?)])
    func fileNameTrackNumbers(_ path: String, _ expected: Int?) {
        #expect(AlbumTrackOrder.fileNameTrackNumber(path) == expected)
    }

    @Test("Displayed album numbers preserve tags and gaps before falling back to file names")
    func displayedNumbersPreserveAlbumPositions() {
        let tracks = [
            song("tagged", disc: 1, track: 7, path: "/Album/02 Title.flac"),
            song("named", disc: 1, track: nil, path: "/Album/12 Title.flac"),
            song("invalid", disc: 1, track: 0, path: "/Album/15 Title.flac"),
            song("unknown", disc: 1, track: -1, path: "/Album/Bonus.flac"),
        ]
        #expect(tracks.enumerated().map {
            AlbumTrackOrder.displayNumber(for: $0.element, indexInDisc: $0.offset)
        } == [7, 12, 15, 4])
    }

    @Test("Unnumbered albums restart their display positions on each disc")
    func displayedFallbackNumbersRestartPerDisc() {
        for disc in [1, 2] {
            let tracks = [
                song("first", disc: disc, track: nil),
                song("second", disc: disc, track: nil),
            ]
            #expect(tracks.enumerated().map {
                AlbumTrackOrder.displayNumber(for: $0.element, indexInDisc: $0.offset)
            } == [1, 2])
        }
    }

    private func song(
        _ id: String, disc: Int?, track: Int?, title: String? = nil,
        format: AudioFormat = .flac, path: String? = nil
    ) -> Song {
        Song(id: id, title: title ?? id, albumID: "album", trackNumber: track,
             discNumber: disc, fileFormat: format, filePath: path ?? "\(id).\(format.rawValue)",
             sourceID: "source")
    }

    @Test("A folder holding files renamed from another release goes by file name")
    func folderWithRenamedFilesFollowsNames() {
        let folder = "/有声书/仙界篇-关彦之/1-500/"
        let songs = [
            song("201", disc: nil, track: 201, title: "第201集 线索（1）", path: folder + "关彦之 - 第201集 线索（1）_HQ.mp3"),
            song("202", disc: nil, track: 202, title: "第202集 线索（2）", path: folder + "关彦之 - 第202集 线索（2）_HQ.mp3"),
            // Copied from the omnibus edition and renamed; its tags still count that edition.
            song("1", disc: nil, track: 4969, title: "第4969集 狐女1 (凡人仙界篇)", path: folder + "关彦之 - 第1集 狐女（1）_HQ.mp3"),
            song("2", disc: nil, track: 4970, title: "第4970集 狐女2 (凡人仙界篇)", path: folder + "关彦之 - 第2集 狐女（2）_HQ.mp3"),
            song("203", disc: nil, track: 203, title: "第203集 天选", path: folder + "关彦之 - 第203集 天选_HQ.mp3"),
        ]
        #expect(LibraryFolderTrackOrder.sorted(songs).map(\.id) == ["1", "2", "201", "202", "203"])
        #expect(LibraryFolderTrackOrder.sortedIDs(at: [4, 0, 3, 2, 1], in: songs) == ["1", "2", "201", "202", "203"])
        #expect(LibraryFolderBrowsePolicy.sortedSongs(songs).map(\.id) == ["1", "2", "201", "202", "203"])

        // Names and tags that agree throughout, or a folder renumbered
        // throughout, keep track order.
        let agreeing = Array(songs.filter { $0.id.count == 3 }.reversed())
        #expect(LibraryFolderTrackOrder.sorted(agreeing).map(\.id) == AlbumTrackOrder.sorted(agreeing).map(\.id))
        let renumbered = [
            song("b", disc: nil, track: 2, title: "第2集", path: "/书/第101集.mp3"),
            song("a", disc: nil, track: 1, title: "第1集", path: "/书/第102集.mp3"),
        ]
        #expect(LibraryFolderTrackOrder.sorted(renumbered).map(\.id) == ["a", "b"])
        #expect(LibraryFolderTrackOrder.sortedIDs(at: [0, 1], in: renumbered) == ["a", "b"])
    }

    @Test("A folder whose tags leave a chapter without a place goes by the numbered names, as the shelf does")
    func folderWithIncompleteTagsFollowsNumberedNames() {
        let book = "/有声书/长夜/"
        // A missing track and a track two chapters share: track order put
        // "0-1" (read from its name as track 1) between the "x-5" chapters.
        let missing = [
            song("b", disc: nil, track: 1, title: "风起", path: book + "1-5 风起.mp3"),
            song("c", disc: nil, track: 3, title: "夜行", path: book + "3-6 夜行.mp3"),
            song("a", disc: nil, track: nil, title: "序幕", path: book + "0-1 序幕.mp3"),
            song("d", disc: nil, track: 1, title: "归途", path: book + "1-12 归途.mp3"),
        ]
        let repeated = [
            song("143", disc: nil, track: 1, title: "鬼吹灯 143", path: "/有声书/鬼吹灯/第143集.mp3"),
            song("001", disc: nil, track: 1, title: "鬼吹灯 1", path: "/有声书/鬼吹灯/第001集.mp3"),
            song("016", disc: nil, track: 2, title: "鬼吹灯 16", path: "/有声书/鬼吹灯/第016集.mp3"),
        ]
        for (songs, expected) in [(missing, ["a", "b", "d", "c"]), (repeated, ["001", "016", "143"])] {
            #expect(LibraryFolderTrackOrder.sorted(songs, catalogSourceIDs: []).map(\.id) == expected)
            #expect(LibraryFolderTrackOrder.sortedIDs(
                at: Array(songs.indices.reversed()), in: songs, catalogSourceIDs: []
            ) == expected)
            let shelf = SpokenWordBookGrouping.books(
                from: songs.map { SpokenWordBookItem(song: $0) }, catalogSourceIDs: []
            )
            #expect(shelf.count == 1)
            #expect(shelf.first?.items.map(\.id) == expected)
        }

        // A server catalogue names no file: its titles carry the numbers.
        let catalogue = [
            song("15", disc: nil, track: 1, title: "1-5", path: "/songs/77.mp3"),
            song("01", disc: nil, track: nil, title: "0-1", path: "/songs/9a.mp3"),
            song("36", disc: nil, track: 3, title: "3-6", path: "/songs/12.mp3"),
        ]
        #expect(LibraryFolderTrackOrder.sorted(catalogue, catalogSourceIDs: ["source"]).map(\.id) == ["01", "15", "36"])
    }

    @Test("Tags that place every song, or names without a number each, keep the folder in track order")
    func folderWithCompleteTagsOrUnnumberedNamesKeepsTrackOrder() {
        let complete = [
            song("b", disc: nil, track: 1, title: "B", path: "/Album/Part 2.mp3"),
            song("a", disc: nil, track: 2, title: "A", path: "/Album/Part 1.mp3"),
        ]
        #expect(LibraryFolderTrackOrder.sorted(complete, catalogSourceIDs: []).map(\.id) == ["b", "a"])
        let unnumbered = [
            song("intro", disc: nil, track: nil, title: "Introduction", path: "/Album/Introduction.mp3"),
            song("two", disc: nil, track: 2, title: "Two", path: "/Album/02.mp3"),
            song("one", disc: nil, track: 1, title: "One", path: "/Album/01.mp3"),
        ]
        #expect(LibraryFolderTrackOrder.sorted(unnumbered, catalogSourceIDs: []).map(\.id) == ["one", "two", "intro"])
        #expect(LibraryFolderTrackOrder.sorted(unnumbered, catalogSourceIDs: []).map(\.id)
            == AlbumTrackOrder.sorted(unnumbered).map(\.id))
    }

    @Test("A folder of audiobook chapters reads in the order the shelf gives the book")
    func spokenWordFolderFollowsShelfOrder() {
        let book = "/有声书/盗墓笔记/"
        // A chapter named without a number keeps the folder on its tags, which
        // leave two chapters sharing track 1 and count "00" as a track: the
        // shelf breaks the tie by file name and puts track 0 first, where track
        // order went by title and read "00" as no track at all.
        let songs = [
            song("b", disc: nil, track: 1, title: "怒海潜沙", path: book + "02 怒海潜沙.mp3"),
            song("a", disc: nil, track: 1, title: "七星鲁王宫", path: book + "01 七星鲁王宫.mp3"),
            song("intro", disc: nil, track: nil, title: "楔子", path: book + "楔子.mp3"),
            song("c", disc: nil, track: 0, title: "片花", path: book + "00 片花.mp3"),
        ]
        let chapters = Set(songs.map(\.id))
        let shelf = SpokenWordBookGrouping.books(from: songs.map { SpokenWordBookItem(song: $0) }, catalogSourceIDs: [])
        let expected = shelf.flatMap { $0.items.map(\.id) }
        #expect(expected.count == songs.count)
        #expect(expected.first == "c")
        #expect(LibraryFolderTrackOrder.sorted(songs, catalogSourceIDs: [], spokenWordSongIDs: chapters).map(\.id) == expected)
        #expect(LibraryFolderTrackOrder.sortedIDs(
            at: [3, 2, 1, 0], in: songs, catalogSourceIDs: [], spokenWordSongIDs: chapters
        ) == expected)
        #expect(LibraryFolderBrowsePolicy.sortedSongs(songs, spokenWordSongIDs: chapters).map(\.id) == expected)
        // Track order alone disagreed with the shelf: that was the mismatch between the two pages.
        #expect(LibraryFolderTrackOrder.sorted(songs, catalogSourceIDs: []).map(\.id) != expected)
        // A folder with a music file among the chapters keeps track order.
        #expect(LibraryFolderTrackOrder.sorted(songs, catalogSourceIDs: [], spokenWordSongIDs: ["a", "b", "c"]).map(\.id)
            == LibraryFolderTrackOrder.sorted(songs, catalogSourceIDs: []).map(\.id))
    }

    @Test("Ordering a folder by offsets gives the same IDs as ordering its songs")
    func sortedIDsMatchSortedSongs() {
        let titles = ["b", "A", "a", "c", "10 x", "2 x"]
        let library = (0..<120).map { index in
            Song(
                id: String(format: "id-%03d", 119 - index),
                title: titles[index % titles.count],
                trackNumber: index % 5 == 0 ? nil : (index % 7) - 1,
                discNumber: index % 9 == 0 ? 2 : (index % 4 == 0 ? nil : 1),
                fileFormat: .flac,
                filePath: index % 3 == 0 ? "/m/\(index % 11) Song.flac" : "/m/Song \(index).flac",
                sourceID: "s"
            )
        }
        for offsets in [Array(0..<120), Array((0..<120).reversed()), stride(from: 3, to: 120, by: 7).map { $0 }, [5], []] {
            #expect(
                AlbumTrackOrder.sortedIDs(at: offsets, in: library)
                    == AlbumTrackOrder.sorted(offsets.map { library[$0] }).map(\.id)
            )
        }
    }

    @Test("Folder pages keep track order unless the user picked a song-list sort")
    func folderSongOrderFollowsTheStoredChoice() throws {
        let songs = [
            song("t2", disc: 1, track: 2, title: "Alpha"),
            song("t3", disc: 1, track: 3, title: "Bravo"),
            song("t1", disc: 1, track: 1, title: "Charlie"),
        ]
        #expect(LibraryFolderBrowsePolicy.sortedSongs(songs, order: .trackOrder).map(\.id) == ["t1", "t2", "t3"])
        #expect(LibraryFolderBrowsePolicy.sortedSongs(songs, order: .sorted(.title)).map(\.id) == ["t2", "t3", "t1"])
        #expect(LibraryFolderBrowsePolicy.sortedSongs(songs, order: .sorted(.titleDescending)).map(\.id) == ["t1", "t3", "t2"])

        #expect(HomeFolderSongOrder(storageValue: "") == .trackOrder)
        #expect(HomeFolderSongOrder(storageValue: "nonsense") == .trackOrder)
        #expect(HomeFolderSongOrder(storageValue: "artistDescending") == .sorted(.artistDescending))
        // Sorts that need play counts or download state are not offered for folders.
        #expect(HomeFolderSongOrder(storageValue: "playCountDescending") == .trackOrder)
        #expect(HomeFolderSongOrder(storageValue: "downloadedFirst") == .trackOrder)
        for order in [HomeFolderSongOrder.trackOrder, .sorted(.album), .sorted(.genre), .sorted(.genreDescending), .sorted(.dateAddedOldest)] {
            #expect(HomeFolderSongOrder(storageValue: order.storageValue) == order)
        }

        let suiteName = "HomeFolderSongOrderTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        #expect(HomeFolderSongOrderPreference.load(from: defaults) == .trackOrder)
        defaults.set("format", forKey: HomeFolderSongOrderPreference.storageKey)
        #expect(HomeFolderSongOrderPreference.load(from: defaults) == .sorted(.format))
    }

    @Test("Folder title language priority stays fixed in both directions")
    func folderTitleLanguagePriority() {
        let titles = ["Bell", "安静", "Apple", "北京", "2 Intro", "# Outro", " ", "Ωmega"]
        let songs = titles.map { song($0, disc: 1, track: 1, title: $0) }
        for priority in FolderTitleLanguagePriority.allCases {
            for ascending in [true, false] {
                let order = HomeFolderSongOrder.titleLanguageFirst(priority, ascending: ascending)
                let english = ascending ? ["Apple", "Bell"] : ["Bell", "Apple"]
                let chinese = ascending ? ["安静", "北京"] : ["北京", "安静"]
                let expected = priority == .englishFirst ? english + chinese : chinese + english
                let actual = LibraryFolderBrowsePolicy.sortedSongs(songs, order: order).map(\.id)
                #expect(Array(actual.prefix(4)) == expected)
                #expect(Set(actual.suffix(4)) == Set(["2 Intro", "# Outro", " ", "Ωmega"]))
                #expect(HomeFolderSongOrder(storageValue: order.storageValue) == order)
                #expect(order.selectingTitleLanguage(priority) == order)
                #expect(order.withAscending(!ascending).isAscending == !ascending)
                #expect(order.selecting(.title) == .sorted(.title))
                #expect(order.selecting(nil) == .trackOrder)
            }
        }
        #expect(HomeFolderSongOrder.trackOrder.selectingTitleLanguage(.englishFirst)
            == .titleLanguageFirst(.englishFirst, ascending: true))
    }

    @Test("Folder title grouping handles whitespace, mixed scripts and Unicode variants")
    func folderTitleLanguageUnicode() {
        let latin = ["  Apple 中文", "Écho", "Ａlpha"]
        let chinese = ["  安 Apple", "愛", "𠀀"]
        let others = ["1 Apple", "#爱", "Ωmega", "", "   "]
        let songs = (others + chinese + latin).map { song($0, disc: 1, track: 1, title: $0) }
        for priority in FolderTitleLanguagePriority.allCases {
            let actual = LibraryFolderBrowsePolicy.sortedSongs(
                songs, order: .titleLanguageFirst(priority, ascending: true)
            ).map(\.id)
            #expect(Set(actual.prefix(3)) == Set(priority == .englishFirst ? latin : chinese))
            #expect(Set(actual.dropFirst(3).prefix(3)) == Set(priority == .englishFirst ? chinese : latin))
            #expect(Set(actual.suffix(others.count)) == Set(others))
        }
    }

    @Test("Original names preserve numeric directory and filename order instead of metadata order")
    func originalFolderNames() {
        let names = ["10 晨光 [FLAC]", "2 海风 [FLAC]", "01 夜航 [FLAC]"]
        let nodes = names.map { name in
            LibraryFolderNode(
                id: LibraryFolderNodeID(sourceID: "source", kind: .folder, normalizedRelativePath: "/" + name),
                parentID: nil, sourceID: "source", kind: .folder, displayName: name,
                directSongCount: 1, descendantSongCount: 1, childNodeCount: 0
            )
        }
        let songs = [
            song("ten", disc: 1, track: 1, title: "Alpha", path: "/Album/10 Alpha.flac"),
            song("two", disc: 1, track: 3, title: "Zulu", path: "/Album/2 Zulu.flac"),
            song("one", disc: 1, track: 2, title: "Middle", path: "/Album/01 Middle.flac"),
        ]
        for ascending in [true, false] {
            let order = HomeFolderSongOrder.originalName(ascending: ascending)
            let expectedNames = [names[2], names[1], names[0]]
            let expectedIDs = ["one", "two", "ten"]
            #expect(LibraryFolderBrowsePolicy.sortedNodes(nodes, order: order).map(\.displayName)
                == (ascending ? expectedNames : Array(expectedNames.reversed())).map(Optional.some))
            #expect(LibraryFolderBrowsePolicy.sortedSongs(songs, order: order).map(\.id)
                == (ascending ? expectedIDs : Array(expectedIDs.reversed())))
            #expect(HomeFolderSongOrder(storageValue: order.storageValue) == order)
            #expect(order.selectingOriginalName() == order)
            #expect(order.withAscending(!ascending).isAscending == !ascending)
            #expect(order.selecting(nil) == .trackOrder)
        }
        #expect(HomeFolderSongOrder.trackOrder.selectingOriginalName() == .originalName(ascending: true))
        #expect(LibraryFolderBrowsePolicy.sortedNodes(nodes, order: .trackOrder).map(\.id) == nodes.map(\.id))
        let opaque = [
            song("b", disc: nil, track: nil, title: "Beta", path: "100"),
            song("a", disc: nil, track: nil, title: "Alpha", path: "900"),
        ]
        #expect(LibraryFolderBrowsePolicy.sortedSongs(opaque, order: .originalName(ascending: true)).map(\.id) == ["a", "b"])
    }

    @Test("Title language priority also sorts the visible child folders")
    func folderNodeLanguagePriority() {
        let names = ["Bell", "安静", "Apple", "北京"]
        let nodes = names.map { name in
            LibraryFolderNode(
                id: LibraryFolderNodeID(sourceID: "source", kind: .folder, normalizedRelativePath: "/" + name),
                parentID: nil, sourceID: "source", kind: .folder, displayName: name,
                directSongCount: 1, descendantSongCount: 1, childNodeCount: 0
            )
        }
        #expect(LibraryFolderBrowsePolicy.sortedNodes(nodes, order: .titleLanguageFirst(.englishFirst, ascending: true)).map(\.displayName)
            == ["Apple", "Bell", "安静", "北京"])
        #expect(LibraryFolderBrowsePolicy.sortedNodes(nodes, order: .titleLanguageFirst(.chineseFirst, ascending: false)).map(\.displayName)
            == ["北京", "安静", "Bell", "Apple"])
    }

    @Test("Choosing a folder sort never flips the direction by itself")
    func folderSongOrderSelection() {
        let byTitle = HomeFolderSongOrder.trackOrder.selecting(.title)
        #expect(byTitle == .sorted(.title))
        // Picking the current criterion again keeps it as it is.
        #expect(byTitle.selecting(.title) == .sorted(.title))
        // Newest first is the natural start for dates.
        #expect(byTitle.selecting(.dateAdded) == .sorted(.dateAdded))
        #expect(byTitle.selecting(nil) == .trackOrder)
        #expect(byTitle.criterion == .title)
        #expect(HomeFolderSongOrder.trackOrder.criterion == nil)
        #expect(HomeFolderSongOrder.trackOrder.listOrder == nil)
        #expect(HomeFolderSongOrder.sorted(.albumDescending).listOrder == .albumDescending)

        #expect(byTitle.withAscending(false) == .sorted(.titleDescending))
        #expect(byTitle.withAscending(true) == .sorted(.title))
        #expect(HomeFolderSongOrder.trackOrder.withAscending(false) == .trackOrder)

        let byGenre = HomeFolderSongOrder.trackOrder.selecting(.genre)
        #expect(byGenre == .sorted(.genre))
        #expect(byGenre.withAscending(false) == .sorted(.genreDescending))
        var jazzB = song("g-jazz-2", disc: 1, track: 2, title: "Two")
        jazzB.genre = "Jazz"
        var jazzA = song("g-jazz-1", disc: 1, track: 1, title: "One")
        jazzA.genre = "Jazz"
        var rock = song("g-rock", disc: 1, track: 3, title: "Three")
        rock.genre = "Rock"
        var blank = song("g-empty-2", disc: 1, track: 4, title: "Four")
        blank.genre = ""
        let missing = song("g-empty-1", disc: 1, track: 5, title: "Five")
        let genreMixed = [blank, rock, jazzB, missing, jazzA]
        #expect(LibraryFolderBrowsePolicy.sortedSongs(genreMixed, order: .sorted(.genre)).map(\.id)
            == ["g-jazz-1", "g-jazz-2", "g-rock", "g-empty-1", "g-empty-2"])
        #expect(LibraryFolderBrowsePolicy.sortedSongs(genreMixed, order: .sorted(.genreDescending)).map(\.id)
            == ["g-rock", "g-jazz-1", "g-jazz-2", "g-empty-1", "g-empty-2"])
    }
}
