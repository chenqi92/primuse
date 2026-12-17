import Foundation
import Testing
@testable import PrimuseKit

@Suite("Spoken-word books from badly tagged files")
struct SpokenWordBookGroupingRulesTests {
    private func item(
        _ id: String,
        title: String? = nil,
        album: String? = nil,
        albumArtist: String? = nil,
        artist: String? = nil,
        disc: Int? = nil,
        track: Int? = nil,
        path: String,
        source: String = "nas"
    ) -> SpokenWordBookItem {
        SpokenWordBookItem(
            id: id,
            title: title ?? id,
            albumTitle: album,
            albumArtist: albumArtist,
            artist: artist,
            discNumber: disc,
            trackNumber: track,
            duration: 600,
            fileName: path,
            sourceID: source
        )
    }

    @Test("A different narrator per episode does not split the book")
    func trackArtistDoesNotSplit() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", album: "雾港", artist: "主播甲", track: 1, path: "a/1.mp3"),
            item("2", album: "雾港", artist: "主播甲&主播乙", track: 2, path: "b/2.mp3"),
            item("3", album: "雾港", artist: "主播乙", track: 3, path: "3.mp3"),
        ])
        #expect(books.count == 1)
        #expect(books[0].items.map(\.id) == ["1", "2", "3"])
        #expect(books[0].author == "主播甲")
    }

    @Test("Chapter numbering on the album is stripped")
    func numberedAlbums() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", album: "雾港 第01集", path: "x/1.mp3"),
            item("2", album: "雾港 第02集", path: "y/2.mp3"),
            item("3", album: "雾港-第十二集", path: "z/3.mp3"),
            item("4", album: "Dustmere 01", path: "p/4.mp3"),
            item("5", album: "Dustmere - Part 2", path: "q/5.mp3"),
            item("6", album: "Dustmere (3)", path: "r/6.mp3"),
            item("7", album: "Dustmere Chapter 4", path: "s/7.mp3"),
        ])
        #expect(books.count == 2)
        #expect(Set(books.map(\.title)) == ["雾港", "Dustmere"])
    }

    @Test("Volume numbers are kept: they are separate books")
    func volumesStayApart() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", album: "雾港 第一部", path: "a/1.mp3"),
            item("2", album: "雾港 第二部", path: "b/2.mp3"),
            item("3", album: "Book 2", path: "c/3.mp3"),
            item("4", album: "Room 101", path: "d/4.mp3"),
        ])
        #expect(books.count == 4)
        #expect(books.contains { $0.title == "Room 101" })
        #expect(books.contains { $0.title == "Book 2" })
    }

    @Test("Untagged files in one folder are one book named after the folder")
    func untaggedFolder() {
        let books = SpokenWordBookGrouping.books(from: [
            item("2", title: "002", path: "有声书/纸镇那些事儿/002.mp3"),
            item("1", title: "001", path: "有声书/纸镇那些事儿/001.mp3"),
            item("3", title: "003", path: "有声书/纸镇那些事儿/003.mp3"),
            item("x", title: "001", path: "有声书/荒灯记/001.mp3"),
        ])
        #expect(books.count == 2)
        let zhen = books.first { $0.title == "纸镇那些事儿" }
        #expect(zhen?.items.map(\.id) == ["1", "2", "3"])
    }

    @Test("A chapter title copied into the album counts as no album")
    func albumCopiesChapterTitle() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", title: "第1章 雾中边界", album: "第1章 雾中边界", path: "雾港/1.mp3"),
            item("2", title: "第2章 棋局", album: "第2章 棋局", path: "雾港/2.mp3"),
            item("3", title: "03 灯塔和守夜人", album: "03 灯塔和守夜人", path: "雾港/3.mp3"),
        ])
        #expect(books.count == 1)
        #expect(books[0].title == "雾港")
    }

    @Test("An unnumbered single-file book whose album repeats its title stays itself")
    func singleFileBooks() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", title: "Dustmere", album: "Dustmere", path: "Books/Dustmere.m4b"),
            item("2", title: "Emma", album: "Emma", path: "Books/Emma.m4b"),
        ])
        #expect(books.count == 2)
    }

    @Test("Untagged files join the one album their folder holds")
    func looseFilesJoinFolderAlbum() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", album: "荒灯记", track: 1, path: "荒灯记/01.mp3"),
            item("2", album: "荒灯记", track: 2, path: "荒灯记/02.mp3"),
            item("3", title: "03", path: "荒灯记/03.mp3"),
        ])
        #expect(books.count == 1)
        #expect(books[0].title == "荒灯记")
        #expect(books[0].items.map(\.id) == ["1", "2", "3"])
    }

    @Test("A folder of several tagged books keeps them apart")
    func flatFolderOfBooks() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", album: "Dustmere", track: 1, path: "Books/d1.mp3"),
            item("2", album: "Dustmere", track: 2, path: "Books/d2.mp3"),
            item("3", album: "Emma", track: 1, path: "Books/e1.mp3"),
            item("4", title: "loose", path: "Books/loose.mp3"),
        ])
        #expect(books.count == 3)
        #expect(books.first { $0.title == "Dustmere" }?.items.count == 2)
    }

    @Test("Album artists that differ inside one folder are still one book")
    func albumArtistVariantsInFolder() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", album: "Dustmere", albumArtist: "Frank Testwood", track: 1, path: "Dustmere/1.mp3"),
            item("2", album: "Dustmere", albumArtist: "Frank Testwood; Scott Mockley", track: 2, path: "Dustmere/2.mp3"),
            item("3", album: "Dustmere", track: 3, path: "Dustmere/3.mp3"),
        ])
        #expect(books.count == 1)
    }

    @Test("Items without an album artist take the only one their album has")
    func missingAlbumArtist() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", album: "Dustmere", albumArtist: "Frank Testwood", path: "a/1.mp3"),
            item("2", album: "Dustmere", path: "b/2.mp3"),
        ])
        #expect(books.count == 1)
    }

    @Test("Disc folders count as their parent and order before tracks")
    func discFolders() {
        let books = SpokenWordBookGrouping.books(from: [
            item("d2t1", album: "Dustmere", track: 1, path: "Dustmere/CD2/01.mp3"),
            item("d1t2", album: "Dustmere", track: 2, path: "Dustmere/CD1/02.mp3"),
            item("d1t1", album: "Dustmere", track: 1, path: "Dustmere/CD1/01.mp3"),
            item("d2t2", title: "02", path: "Dustmere/Disc 2/02.mp3"),
        ])
        #expect(books.count == 1)
        #expect(books[0].items.map(\.id) == ["d1t1", "d1t2", "d2t1", "d2t2"])
    }

    @Test("The same folder path on two sources is two books")
    func sourcesSeparateFolders() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", title: "001", path: "Book/001.mp3", source: "a"),
            item("2", title: "001", path: "Book/001.mp3", source: "b"),
        ])
        #expect(books.count == 2)
    }

    @Test("Files at a source's root with no album stand alone")
    func rootFilesStandAlone() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", title: "001", path: "001.mp3"),
            item("2", title: "002", path: "002.mp3"),
        ])
        #expect(books.count == 2)
    }

    @Test("bookIDs agrees with the books")
    func bookIDsMatchBooks() {
        let items = [
            item("1", album: "荒灯记", path: "荒灯记/01.mp3"),
            item("2", title: "02", path: "荒灯记/02.mp3"),
            item("3", title: "x", path: "x.mp3"),
        ]
        let ids = SpokenWordBookGrouping.bookIDs(for: items)
        for book in SpokenWordBookGrouping.books(from: items) {
            for member in book.items { #expect(ids[member.id] == book.id) }
        }
    }

    // MARK: Two recordings of one book

    @Test("Two recordings in their own folders, tagged alike, are two books")
    func versionsInFoldersSplit() {
        let books = SpokenWordBookGrouping.books(from: [
            item("a1", title: "第1集", album: "雾港", albumArtist: "刘试欣", track: 1, path: "雾港 张三版/01.mp3"),
            item("a2", title: "第2集", album: "雾港", albumArtist: "刘试欣", track: 2, path: "雾港 张三版/02.mp3"),
            item("a3", title: "第3集", album: "雾港", albumArtist: "刘试欣", track: 3, path: "雾港 张三版/03.mp3"),
            item("b1", title: "第1集", album: "雾港", albumArtist: "刘试欣", track: 1, path: "李四演播/01.mp3"),
            item("b2", title: "第2集", album: "雾港", albumArtist: "刘试欣", track: 2, path: "李四演播/02.mp3"),
        ])
        #expect(books.count == 2)
        let larger = books.first { $0.items.count == 3 }
        let smaller = books.first { $0.items.count == 2 }
        #expect(larger?.items.map(\.id) == ["a1", "a2", "a3"])
        #expect(smaller?.items.map(\.id) == ["b1", "b2"])
        // The part with the larger folder keeps the id the whole book had.
        #expect(larger?.id == "book:雾港\u{1F}刘试欣")
        #expect(larger?.title == "雾港 张三版")
        #expect(smaller?.title == "雾港 \u{00B7} 李四演播")
    }

    @Test("Recordings without track numbers clash on their episode titles")
    func versionsWithoutTracksSplit() {
        let books = SpokenWordBookGrouping.books(from: [
            item("a1", title: "第一回", album: "石桥梦", path: "A/1.mp3"),
            item("a2", title: "第二回", album: "石桥梦", path: "A/2.mp3"),
            item("b1", title: "第一回", album: "石桥梦", path: "B/1.mp3"),
            item("b2", title: "第二回", album: "石桥梦", path: "B/2.mp3"),
        ])
        #expect(books.count == 2)
    }

    @Test("Folders that continue the numbering stay one book")
    func continuingFoldersStay() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", album: "雾港", track: 1, path: "雾港/001-002/1.mp3"),
            item("2", album: "雾港", track: 2, path: "雾港/001-002/2.mp3"),
            item("3", album: "雾港", track: 3, path: "雾港/003-004/3.mp3"),
            item("4", album: "雾港", track: 4, path: "雾港/003-004/4.mp3"),
        ])
        #expect(books.count == 1)
        #expect(books[0].items.map(\.id) == ["1", "2", "3", "4"])
    }

    @Test("Volumes told apart by disc number stay one book")
    func discTaggedVolumesStay() {
        let books = SpokenWordBookGrouping.books(from: [
            item("v1c1", title: "第一章", album: "Dustmere", disc: 1, track: 1, path: "Dustmere/Vol 1/1.mp3"),
            item("v1c2", title: "第二章", album: "Dustmere", disc: 1, track: 2, path: "Dustmere/Vol 1/2.mp3"),
            item("v2c1", title: "第一章", album: "Dustmere", disc: 2, track: 1, path: "Dustmere/Vol 2/1.mp3"),
            item("v2c2", title: "第二章", album: "Dustmere", disc: 2, track: 2, path: "Dustmere/Vol 2/2.mp3"),
        ])
        #expect(books.count == 1)
        #expect(books[0].items.map(\.id) == ["v1c1", "v1c2", "v2c1", "v2c2"])
    }

    @Test("A single stray copy elsewhere does not split the book")
    func strayCopyStays() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", album: "Dustmere", track: 1, path: "Dustmere/1.mp3"),
            item("2", album: "Dustmere", track: 2, path: "Dustmere/2.mp3"),
            item("3", album: "Dustmere", track: 3, path: "Dustmere/3.mp3"),
            item("copy", album: "Dustmere", track: 1, path: "Downloads/1.mp3"),
        ])
        #expect(books.count == 1)
    }

    @Test("Bare-number titles are no place: range folders restarting 01 stay whole")
    func bareNumberTitlesStay() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", title: "01", album: "荒灯记", path: "荒灯记/1-2/01.mp3"),
            item("2", title: "02", album: "荒灯记", path: "荒灯记/1-2/02.mp3"),
            item("3", title: "01", album: "荒灯记", path: "荒灯记/3-4/01.mp3"),
            item("4", title: "02", album: "荒灯记", path: "荒灯记/3-4/02.mp3"),
        ])
        #expect(books.count == 1)
    }

    @Test("Untagged episodes of each recording follow their own folder")
    func looseEpisodesFollowTheirFolder() {
        let books = SpokenWordBookGrouping.books(from: [
            item("a1", title: "第1集", album: "雾港", track: 1, path: "A/01.mp3"),
            item("a2", title: "第2集", album: "雾港", track: 2, path: "A/02.mp3"),
            item("a3", title: "第3集", path: "A/03.mp3"),
            item("b1", title: "第1集", album: "雾港", track: 1, path: "B/01.mp3"),
            item("b2", title: "第2集", album: "雾港", track: 2, path: "B/02.mp3"),
            item("b3", title: "第3集", path: "B/03.mp3"),
        ])
        #expect(books.count == 2)
        #expect(Set(books.map { Set($0.items.map(\.id)) }) == [["a1", "a2", "a3"], ["b1", "b2", "b3"]])
    }

    @Test("bookIDs agrees with split books")
    func splitBookIDsMatchBooks() {
        let items = [
            item("a1", title: "第1集", album: "雾港", track: 1, path: "A/01.mp3"),
            item("a2", title: "第2集", album: "雾港", track: 2, path: "A/02.mp3"),
            item("b1", title: "第1集", album: "雾港", track: 1, path: "B/01.mp3"),
            item("b2", title: "第2集", album: "雾港", track: 2, path: "B/02.mp3"),
        ]
        let ids = SpokenWordBookGrouping.bookIDs(for: items)
        let books = SpokenWordBookGrouping.books(from: items)
        #expect(Set(books.map(\.id)).count == 2)
        for book in books {
            for member in book.items { #expect(ids[member.id] == book.id) }
        }
    }

    // MARK: Server catalogues

    @Test("A server catalogue's made-up paths are no folder")
    func catalogPathsNameNoFolder() {
        let items = [
            item("1", album: "雾港", albumArtist: "张三", track: 1, path: "/songs/aa1.mp3", source: "navidrome"),
            item("2", album: "雾港", albumArtist: "李四", track: 1, path: "/songs/bb2.mp3", source: "navidrome"),
            item("3", title: "访谈", path: "/songs/cc3.mp3", source: "navidrome"),
            item("4", title: "花絮", path: "/songs/dd4.mp3", source: "navidrome"),
        ]
        // Taken as a folder, the made-up `/songs` joins the two recordings and
        // every untagged item.
        let asFolder = SpokenWordBookGroupingRules.assign(items, catalogSourceIDs: [])
        #expect(asFolder.bookIDs["1"] == asFolder.bookIDs["2"])
        #expect(asFolder.bookIDs["3"] == asFolder.bookIDs["4"])

        let asCatalogue = SpokenWordBookGroupingRules.assign(items, catalogSourceIDs: ["navidrome"])
        #expect(asCatalogue.bookIDs["1"] != asCatalogue.bookIDs["2"])
        #expect(asCatalogue.bookIDs["3"] != asCatalogue.bookIDs["4"])
        #expect(asCatalogue.bookIDs["1"] == "book:雾港\u{1F}张三")
    }

    @Test("A server catalogue's chapters go by title, not by item id")
    func catalogueChaptersFollowTitles() {
        let items = [
            item("1", title: "10 终章", album: "雾港", path: "/songs/0f3a.mp3", source: "navidrome"),
            item("2", title: "02 喧嚣年代", album: "雾港", path: "/songs/9c1d.mp3", source: "navidrome"),
            item("3", title: "01 雾中边界", album: "雾港", path: "/songs/d27e.mp3", source: "navidrome"),
        ]
        let catalogue = SpokenWordBookGrouping.books(from: items, catalogSourceIDs: ["navidrome"])
        #expect(catalogue.count == 1)
        #expect(catalogue.first?.items.map(\.id) == ["3", "2", "1"])

        // A real path still decides first.
        let nas = [
            item("a", title: "第二章", album: "环形雷雨", path: "/书/01.mp3"),
            item("b", title: "第一章", album: "环形雷雨", path: "/书/02.mp3"),
        ]
        let byPath = SpokenWordBookGrouping.books(from: nas, catalogSourceIDs: ["navidrome"])
        #expect(byPath.first?.items.map(\.id) == ["a", "b"])
    }

    @Test("A server catalogue's untracked chapter sorts by its numbered title, not last")
    func catalogueUntrackedChapterFollowsTitles() {
        let items = [
            item("15", title: "1-5", album: "长夜", track: 1, path: "/songs/77.mp3", source: "navidrome"),
            item("36", title: "3-6", album: "长夜", track: 3, path: "/songs/12.mp3", source: "navidrome"),
            item("01", title: "0-1", album: "长夜", path: "/songs/9a.mp3", source: "navidrome"),
            item("21", title: "2-1", album: "长夜", track: 2, path: "/songs/c4.mp3", source: "navidrome"),
        ]
        let books = SpokenWordBookGrouping.books(from: items, catalogSourceIDs: ["navidrome"])
        #expect(books.count == 1)
        #expect(books.first?.items.map(\.id) == ["01", "15", "21", "36"])
    }

    @Test("Range and disc folders still order a book that goes by its names")
    func foldersOrderBeforeNames() {
        let books = SpokenWordBookGrouping.books(from: [
            item("b1", album: "荒灯记", path: "荒灯记/Disc 2/第1集.mp3"),
            item("a2", album: "荒灯记", track: 2, path: "荒灯记/CD 1/第2集.mp3"),
            item("a1", album: "荒灯记", path: "荒灯记/CD 1/第1集.mp3"),
        ])
        #expect(books.count == 1)
        #expect(books.first?.items.map(\.id) == ["a1", "a2", "b1"])
    }

    @Test("Only catalogue sources lose their folders")
    func catalogueSetIsPerSource() {
        let items = [
            item("1", title: "访谈", path: "/songs/a.mp3", source: "nas"),
            item("2", title: "花絮", path: "/songs/b.mp3", source: "nas"),
        ]
        let grouped = SpokenWordBookGroupingRules.assign(items, catalogSourceIDs: ["navidrome"])
        #expect(grouped.bookIDs["1"] == grouped.bookIDs["2"])
    }

    @Test("Which source types make their paths up")
    func catalogueSourceTypes() {
        #expect(!MusicSourceType.navidrome.itemPathsNameFolders)
        #expect(!MusicSourceType.jellyfin.itemPathsNameFolders)
        #expect(!MusicSourceType.synologyAudioStation.itemPathsNameFolders)
        #expect(MusicSourceType.audiobookshelf.itemPathsNameFolders)
        #expect(MusicSourceType.tingReader.itemPathsNameFolders)
        #expect(MusicSourceType.webdav.itemPathsNameFolders)
        #expect(MusicSourceType.smb.itemPathsNameFolders)
    }

    // MARK: Files renamed after tagging

    @Test("A file renamed after tagging is told by its name and its numbered title disagreeing")
    func renamedFileDetection() {
        func chapter(_ title: String, _ path: String) -> Int? {
            SpokenWordBookGroupingRules.renamedChapter(of: item("x", title: title, path: path))
        }
        #expect(chapter("第4969集 灯影1 (纸人云界篇)", "书/关样之 - 第1集 灯影（1）_HQ.mp3") == 1)
        #expect(chapter("第４９６９集", "书/第１集.mp3") == 1)
        #expect(chapter("第201集 雾信（1）", "书/关样之 - 第201集 雾信（1）_HQ.mp3") == nil)
        #expect(chapter("第3集", "书/第003集.mp3") == nil)
        // Different counters, or a number on one side only, say nothing.
        #expect(chapter("第1章 开端", "书/第12集.mp3") == nil)
        #expect(chapter("灯影", "书/第1集 灯影.mp3") == nil)
        #expect(chapter("第1集", "书/01.mp3") == nil)
    }

    @Test("Files renamed from another release join their folder's book, in file order")
    func renamedFilesJoinTheirFolder() {
        let single = "纸人渡舟传之云界篇|关样之", omnibus = "纸人渡舟传|精编版|关样之"
        var items: [SpokenWordBookItem] = []
        for number in 1...6 {
            // The single edition; chapters 1, 2, 5 and 6 are files copied from
            // the omnibus and renamed, their tags left as they were.
            let renamed = number != 3 && number != 4
            let folder = number <= 4 ? "1-4" : "5-8"
            items.append(item(
                "s\(number)",
                title: renamed ? "第\(4968 + number)集 (纸人云界篇)" : "第\(number)集",
                album: renamed ? omnibus : single, artist: "关样之",
                track: renamed ? 4968 + number : number,
                path: "有声书/云界篇-关样之/\(folder)/关样之 - 第\(number)集_HQ.mp3"
            ))
        }
        for number in 4969...4974 {
            items.append(item(
                "o\(number)", title: "第\(number)集 (纸人云界篇)", album: omnibus, artist: "关样之", track: number,
                path: "有声书/纸人渡舟传-关样之/4501-5000/第\(number)集 (纸人云界篇).mp3"
            ))
        }
        // A theme song beside the range folders is an album of its own and
        // draws none of the renamed chapters.
        items.append(item("theme", title: "主题曲《渡云谣》", album: "渡云谣", path: "有声书/云界篇-关样之/主题曲.mp3"))
        let books = SpokenWordBookGrouping.books(from: items)
        #expect(books.count == 3)
        #expect(books.first { $0.items.contains { $0.id == "theme" } }?.items.count == 1)
        let singleBook = books.first { $0.items.contains { $0.id == "s3" } }
        #expect(singleBook?.items.map(\.id) == ["s1", "s2", "s3", "s4", "s5", "s6"])
        #expect(singleBook?.title == "纸人渡舟传之云界篇|关样之")
        let omnibusBook = books.first { $0.items.contains { $0.id == "o4969" } }
        #expect(omnibusBook?.items.map(\.id) == ["o4969", "o4970", "o4971", "o4972", "o4973", "o4974"])
        #expect(omnibusBook?.title == omnibus)
        #expect(SpokenWordBookGrouping.bookIDs(for: items)["s1"] == singleBook?.id)
    }

    @Test("Renamed files follow only an album whose chapters their folder confirms")
    func renamedFilesNeedConfirmedChapters() {
        let books = SpokenWordBookGrouping.books(from: [
            item("theme", title: "主题曲", album: "渡云谣", path: "书/主题曲.mp3"),
            item("1", title: "第4969集", album: "合集", track: 4969, path: "书/第1集.mp3"),
            item("2", title: "第4970集", album: "合集", track: 4970, path: "书/第2集.mp3"),
        ])
        #expect(books.count == 2)
        #expect(books.first { $0.items.contains { $0.id == "1" } }?.items.map(\.id) == ["1", "2"])
    }

    @Test("A shorter album tag and untagged files still join the folder's book")
    func decoratedTitlesAndUntaggedFilesJoin() {
        let longAlbum = "纸人渡舟传之云界篇|关样之领衔|再塑经典|精品有声剧"
        let omnibus = "纸人渡舟传|精编版|关样之"
        let root = "有声书/纸人渡舟传之云界篇-关样之"
        var items: [SpokenWordBookItem] = []
        for number in 1...12 {
            let path = "\(root)/1-500/关样之 - 第\(number)集 标题\(number)_HQ.mp3"
            switch number {
            case 3:
                // Same book, its album tag without the decoration.
                items.append(item("s3", title: "第3集 同舟", album: "纸人渡舟传之云界篇", artist: "关样之", path: path))
            case 1, 2:
                items.append(item("s\(number)", title: "第\(4968 + number)集 (纸人云界篇)", album: omnibus,
                                  artist: "关样之", track: 4968 + number, path: path))
            case 4...8:
                items.append(item("s\(number)", title: "第\(number)集 标题\(number)", album: longAlbum,
                                  artist: "关样之", track: number, path: path))
            default:
                // No usable album tag.
                items.append(item("s\(number)", title: "第\(number)集 标题\(number)", artist: "qb2", path: path))
            }
        }
        for number in 4969...4972 {
            items.append(item("o\(number)", title: "第\(number)集", album: omnibus, artist: "关样之", track: number,
                              path: "有声书/纸人渡舟传-关样之/4501-5000/第\(number)集.mp3"))
        }
        let books = SpokenWordBookGrouping.books(from: items)
        #expect(books.count == 2)
        let single = books.first { $0.items.contains { $0.id == "s9" } }
        #expect(single?.items.map(\.id) == (1...12).map { "s\($0)" })
        #expect(single?.title == longAlbum)
        // Renamed files are listed by the chapter their file name gives them.
        #expect(single?.items.first?.title == "第1集 标题1")
        #expect(books.first { $0.items.contains { $0.id == "o4969" } }?.items.count == 4)
    }

    @Test("Book placement carries the renamed files' titles for lists outside the shelf")
    func bookPlacementCarriesRenamedTitles() {
        let longAlbum = "纸人渡舟传之云界篇|关样之领衔|再塑经典|精品有声剧"
        let omnibus = "纸人渡舟传|精编版|关样之"
        let root = "有声书/纸人渡舟传之云界篇-关样之"
        var items: [SpokenWordBookItem] = []
        for number in 1...12 {
            let path = "\(root)/1-500/关样之 - 第\(number)集 标题\(number)_HQ.mp3"
            switch number {
            case 1, 2:
                // Copied from the omnibus edition and renamed; the tags still count that edition.
                items.append(item("s\(number)", title: "第\(4968 + number)集 (纸人云界篇)", album: omnibus,
                                  artist: "关样之", track: 4968 + number, path: path))
            default:
                items.append(item("s\(number)", title: "第\(number)集 标题\(number)", album: longAlbum,
                                  artist: "关样之", track: number, path: path))
            }
        }
        for number in 4969...4972 {
            items.append(item("o\(number)", title: "第\(number)集", album: omnibus, artist: "关样之", track: number,
                              path: "有声书/纸人渡舟传-关样之/4501-5000/第\(number)集.mp3"))
        }
        let placement = SpokenWordBookGrouping.bookPlacement(for: items)
        #expect(placement.bookIDs == SpokenWordBookGrouping.bookIDs(for: items))
        #expect(placement.displayTitles == ["s1": "第1集 标题1", "s2": "第2集 标题2"])
        // The shelf shows the same titles, so a folder listing can borrow them.
        let shelf = SpokenWordBookGrouping.books(from: items).flatMap(\.items)
        #expect(shelf.first { $0.id == "s1" }?.title == "第1集 标题1")
        #expect(shelf.first { $0.id == "s3" }?.title == "第3集 标题3")
    }

    @Test("Untagged files join a book nearly every tagged file shares, not one of two")
    func untaggedFilesJoinOnlyADominantBook() {
        var items = (1...20).map { (number: Int) in item("a\(number)", album: "雾港", track: number, path: "书/a\(number).mp3") }
        items.append(item("theme", title: "主题曲", album: "主题曲合集", path: "书/主题曲.mp3"))
        items.append(item("loose", title: "番外", path: "书/番外.mp3"))
        let books = SpokenWordBookGrouping.books(from: items)
        #expect(books.first { $0.items.contains { $0.id == "a1" } }?.items.contains { $0.id == "loose" } == true)
        #expect(books.first { $0.items.contains { $0.id == "theme" } }?.items.count == 1)

        let mixed = [
            item("x1", album: "雾港", track: 1, path: "下载/x1.mp3"),
            item("x2", album: "雾港", track: 2, path: "下载/x2.mp3"),
            item("y1", album: "环形雷雨", track: 1, path: "下载/y1.mp3"),
            item("y2", album: "环形雷雨", track: 2, path: "下载/y2.mp3"),
            item("z", title: "访谈", path: "下载/z.mp3"),
        ]
        let apart = SpokenWordBookGrouping.books(from: mixed)
        #expect(apart.count == 3)
        #expect(apart.first { $0.items.contains { $0.id == "z" } }?.items.count == 1)
    }

    @Test("Decoration after a separator is the same book; a volume is not")
    func decoratedTitleDetection() {
        #expect(SpokenWordBookGroupingRules.isDecoratedTitle("纸人渡舟传之云界篇|关样之领衔", of: "纸人渡舟传之云界篇"))
        #expect(SpokenWordBookGroupingRules.isDecoratedTitle("dustmere - read by scott mockley", of: "dustmere"))
        #expect(!SpokenWordBookGroupingRules.isDecoratedTitle("雾港 - 第二部", of: "雾港"))
        #expect(!SpokenWordBookGroupingRules.isDecoratedTitle("dustmere (2)", of: "dustmere"))
        #expect(!SpokenWordBookGroupingRules.isDecoratedTitle("雾港2", of: "雾港"))
        #expect(!SpokenWordBookGroupingRules.isDecoratedTitle("雾港全集", of: "雾港"))
        #expect(SpokenWordBookGroupingRules.fileChapterTitle("书/关样之 - 第1集 灯影（1）_HQ.mp3") == "第1集 灯影（1）")
        #expect(SpokenWordBookGroupingRules.fileChapterTitle("书/第12回 [MQ].m4a") == "第12回")
        #expect(SpokenWordBookGroupingRules.fileChapterTitle("书/01 Intro.mp3") == nil)
    }

    @Test("A folder renamed throughout is renumbered on purpose and keeps its tags")
    func renumberedFolderKeepsTags() {
        let books = SpokenWordBookGrouping.books(from: [
            item("1", title: "第1集", album: "雾港", track: 1, path: "雾港/第101集.mp3"),
            item("2", title: "第2集", album: "雾港", track: 2, path: "雾港/第102集.mp3"),
            item("3", title: "第3集", album: "雾港", track: 3, path: "雾港/第103集.mp3"),
        ])
        #expect(books.map(\.id) == ["book:雾港\u{1F}"])
        #expect(books.first?.items.map(\.id) == ["1", "2", "3"])
    }

    @Test("Range folders count as their parent and keep their order when tracks restart")
    func rangeFoldersOrderByRange() {
        let books = SpokenWordBookGrouping.books(from: [
            item("b1", album: "荒灯记", track: 1, path: "荒灯记/101-200/101.mp3"),
            item("b2", album: "荒灯记", track: 2, path: "荒灯记/101-200/102.mp3"),
            item("a1", album: "荒灯记", track: 1, path: "荒灯记/1-100/001.mp3"),
            item("a2", album: "荒灯记", track: 2, path: "荒灯记/1-100/002.mp3"),
        ])
        #expect(books.count == 1)
        #expect(books.first?.items.map(\.id) == ["a1", "a2", "b1", "b2"])
        #expect(books.first?.title == "荒灯记")
    }

    // MARK: - Item-id cloud drives

    /// 有声书/云界篇/1-500/{f1,f2}, 有声书/合集/4501-5000/{c1,c2}; the root has no row.
    private let driveFolders = SpokenWordBookItemFolders(
        fileParents: ["f1": "d-range", "f2": "d-range", "c1": "d-all-range", "c2": "d-all-range"],
        directoryParents: [
            "d-books": "root", "d-yunjie": "d-books", "d-range": "d-yunjie",
            "d-all": "d-books", "d-all-range": "d-all",
        ],
        names: [
            "d-books": "有声书", "d-yunjie": "云界篇-关样之", "d-range": "1-500",
            "d-all": "合集", "d-all-range": "4501-5000",
            "f1": "关样之 - 第1集 灯影（1）.mp3", "f2": "关样之 - 第2集 灯影（2）.mp3",
            "c1": "第4969集 灯影1.mp3", "c2": "第4970集 灯影2.mp3",
        ]
    )

    @Test("An item-id drive's file is read as the path of names its scan saw")
    func itemIDDrivePath() {
        var cache: [String: String] = [:]
        #expect(driveFolders.path(ofFile: "f2", directoryPaths: &cache) == "有声书/云界篇-关样之/1-500/关样之 - 第2集 灯影（2）.mp3")
        #expect(driveFolders.path(ofFile: "c1", directoryPaths: &cache) == "有声书/合集/4501-5000/第4969集 灯影1.mp3")
        #expect(cache["d-range"] == "有声书/云界篇-关样之/1-500")
        #expect(driveFolders.path(ofFile: "unscanned", directoryPaths: &cache) == nil)

        // A nameless folder below the root keeps its id; a "/" in a name stays one component.
        let odd = SpokenWordBookItemFolders(
            fileParents: ["f": "d2"],
            directoryParents: ["d1": "root", "d2": "d1"],
            names: ["d1": "XY/ZW 有声", "f": "01.mp3"]
        )
        var oddCache: [String: String] = [:]
        #expect(odd.path(ofFile: "f", directoryPaths: &oddCache) == "XY\u{2215}ZW 有声/d2/01.mp3")

        // A provider listing a folder as its own ancestor still ends.
        let loop = SpokenWordBookItemFolders(
            fileParents: ["f": "a"], directoryParents: ["a": "b", "b": "a"], names: ["a": "A", "b": "B", "f": "f.mp3"]
        )
        var loopCache: [String: String] = [:]
        #expect(loop.path(ofFile: "f", directoryPaths: &loopCache)?.hasSuffix("A/f.mp3") == true)
    }

    @Test("Two recordings on an item-id drive split by folder as on a NAS")
    func itemIDDriveVersionsSplit() {
        var cache: [String: String] = [:]
        func driveItem(_ id: String, title: String, track: Int) -> SpokenWordBookItem {
            item(id, title: title, album: "纸人渡舟传", artist: "关样之", track: track,
                 path: driveFolders.path(ofFile: id, directoryPaths: &cache) ?? id, source: "drive")
        }
        let items = [
            driveItem("f1", title: "第1集", track: 1), driveItem("f2", title: "第2集", track: 2),
            driveItem("c1", title: "第1集", track: 1), driveItem("c2", title: "第2集", track: 2),
        ]
        let books = SpokenWordBookGrouping.books(from: items)
        #expect(books.count == 2)
        #expect(Set(books.map { $0.items.map(\.id) }) == [["f1", "f2"], ["c1", "c2"]])
        // "1-500" counts as the folder above it, which names the part.
        #expect(Set(books.map(\.title)) == ["纸人渡舟传 · 云界篇-关样之", "纸人渡舟传 · 合集"])

        // Without the scanned folders the file ids name none, and the two interleave.
        let unplaced = items.map { item -> SpokenWordBookItem in
            var copy = item
            copy.fileName = item.id
            return copy
        }
        #expect(SpokenWordBookGrouping.books(from: unplaced).count == 1)
    }

    // MARK: - Item-id drives scanned from the book's own folder

    /// Books of untagged drive files, each item read through `folders` as the app does.
    private func driveBooks(
        _ entries: [(id: String, track: Int?)],
        folders: SpokenWordBookItemFolders
    ) -> [SpokenWordBook] {
        var cache: [String: String] = [:]
        return SpokenWordBookGrouping.books(from: entries.map { entry in
            item(entry.id, track: entry.track,
                 path: folders.path(ofFile: entry.id, directoryPaths: &cache) ?? entry.id, source: "drive")
        })
    }

    @Test("Untagged files lying in the scanned folder itself are one book named after it")
    func itemIDDriveFilesInScanRoot() {
        // 雾港 is what the user picked: the scan index has no row for it.
        let folders = SpokenWordBookItemFolders(
            fileParents: ["e2": "d-santi", "e1": "d-santi", "e3": "d-santi", "loose": "0"],
            directoryParents: [:],
            names: ["e1": "第1集.mp3", "e2": "第2集.mp3", "e3": "第3集.mp3", "loose": "readme.mp3"],
            rootNames: ["d-santi": "雾港"]
        )
        var cache: [String: String] = [:]
        #expect(folders.path(ofFile: "e1", directoryPaths: &cache) == "雾港/第1集.mp3")
        // A drive's own root ("0" for the whole of 123) is no picked folder and names nothing.
        #expect(folders.path(ofFile: "loose", directoryPaths: &cache) == "readme.mp3")

        let books = driveBooks([("e2", nil), ("e1", nil), ("e3", nil)], folders: folders)
        #expect(books.count == 1)
        #expect(books.first?.title == "雾港")
        #expect(books.first?.items.map(\.id) == ["e1", "e2", "e3"])

        // Without the root's name every file stood alone.
        let unnamed = SpokenWordBookItemFolders(
            fileParents: folders.fileParents, directoryParents: [:], names: folders.names
        )
        #expect(driveBooks([("e2", nil), ("e1", nil), ("e3", nil)], folders: unnamed).count == 3)
    }

    @Test("Disc folders right under the scanned folder are one book")
    func itemIDDriveDiscFoldersInScanRoot() {
        let folders = SpokenWordBookItemFolders(
            fileParents: ["c1": "d-cd1", "c2": "d-cd1", "c3": "d-cd2", "c4": "d-cd2"],
            directoryParents: ["d-cd1": "d-book", "d-cd2": "d-book"],
            names: [
                "d-cd1": "CD1", "d-cd2": "CD2",
                "c1": "01.mp3", "c2": "02.mp3", "c3": "01.mp3", "c4": "02.mp3",
            ],
            rootNames: ["d-book": "青石原"]
        )
        var cache: [String: String] = [:]
        #expect(folders.path(ofFile: "c3", directoryPaths: &cache) == "青石原/CD2/01.mp3")

        let entries: [(id: String, track: Int?)] = [("c3", 1), ("c2", 2), ("c4", 2), ("c1", 1)]
        let books = driveBooks(entries, folders: folders)
        #expect(books.count == 1)
        #expect(books.first?.title == "青石原")
        #expect(books.first?.items.map(\.id) == ["c1", "c2", "c3", "c4"])

        var unnamed = folders
        unnamed.rootNames = [:]
        #expect(driveBooks(entries, folders: unnamed).count == 4)
    }

    @Test("Range folders right under the scanned folder are one book, in range order")
    func itemIDDriveRangeFoldersInScanRoot() {
        let folders = SpokenWordBookItemFolders(
            fileParents: ["a1": "d-1", "a2": "d-1", "b1": "d-51", "b2": "d-51"],
            directoryParents: ["d-1": "d-book", "d-51": "d-book"],
            names: [
                "d-1": "1-50", "d-51": "51-100",
                "a1": "001.mp3", "a2": "002.mp3", "b1": "051.mp3", "b2": "052.mp3",
            ],
            rootNames: ["d-book": "荒灯记"]
        )
        let entries: [(id: String, track: Int?)] = [("b1", 1), ("b2", 2), ("a1", 1), ("a2", 2)]
        let books = driveBooks(entries, folders: folders)
        #expect(books.count == 1)
        #expect(books.first?.title == "荒灯记")
        #expect(books.first?.items.map(\.id) == ["a1", "a2", "b1", "b2"])

        var unnamed = folders
        unnamed.rootNames = [:]
        #expect(driveBooks(entries, folders: unnamed).count == 2)
    }

    @Test("Naming the scan root leaves the books its subfolders told apart as they were")
    func itemIDDriveRootNameKeepsDeeperBooks() {
        var named = driveFolders
        named.rootNames = ["root": "我的网盘"]
        var cache: [String: String] = [:]
        var namedCache: [String: String] = [:]
        for file in ["f1", "f2", "c1", "c2"] {
            #expect(named.path(ofFile: file, directoryPaths: &namedCache)
                == driveFolders.path(ofFile: file, directoryPaths: &cache))
        }

        func books(_ folders: SpokenWordBookItemFolders, tagged: Bool) -> [SpokenWordBook] {
            var cache: [String: String] = [:]
            return SpokenWordBookGrouping.books(from: ["f1", "f2", "c1", "c2"].enumerated().map { offset, id in
                item(id, title: "第\(offset % 2 + 1)集", album: tagged ? "纸人渡舟传" : nil, track: offset % 2 + 1,
                     path: folders.path(ofFile: id, directoryPaths: &cache) ?? id, source: "drive")
            })
        }
        for tagged in [true, false] {
            let before = books(driveFolders, tagged: tagged)
            let after = books(named, tagged: tagged)
            #expect(after.map(\.id).sorted() == before.map(\.id).sorted())
            #expect(after.map(\.title).sorted() == before.map(\.title).sorted())
        }
    }

    @Test("Two scanned folders with no known name stay two books, told apart by their ids")
    func itemIDDriveUnnamedRootsStayApart() {
        let folders = SpokenWordBookItemFolders(
            fileParents: ["a1": "r-1", "a2": "r-1", "b1": "r-2", "b2": "r-2"],
            directoryParents: [:],
            names: ["a1": "01.mp3", "a2": "02.mp3", "b1": "01.mp3", "b2": "02.mp3"],
            rootNames: ["r-1": "", "r-2": " "]
        )
        let books = driveBooks([("a1", nil), ("a2", nil), ("b1", nil), ("b2", nil)], folders: folders)
        #expect(books.count == 2)
        #expect(Set(books.map { $0.items.map(\.id) }) == [["a1", "a2"], ["b1", "b2"]])
        #expect(Set(books.map(\.title)) == ["r-1", "r-2"])
    }

    @Test("A book tagged the plain way keeps the id it had before")
    func stableIDs() {
        let items = [
            item("1", album: "Dustmere", albumArtist: "Frank Testwood", path: "Dustmere/1.mp3"),
            item("2", album: "Dustmere", albumArtist: "Frank Testwood", path: "Dustmere/2.mp3"),
        ]
        #expect(SpokenWordBookGrouping.books(from: items).map(\.id) == ["book:dustmere\u{1F}frank testwood"])
    }
}
