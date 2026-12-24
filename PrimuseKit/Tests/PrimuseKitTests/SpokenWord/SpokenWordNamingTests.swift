import Foundation
import Testing
@testable import PrimuseKit

/// 锁屏、CarPlay、手表、小组件、播放页、目录和书页写的书名、章节名都从 `SpokenWordNaming` 来。
@Suite("Spoken-word names")
struct SpokenWordNamingTests {
    private func item(
        _ id: String, _ title: String, track: Int, album: String? = "纸灯记", albumArtist: String? = "刘示文",
        artist: String? = "演播甲", path: String? = nil, source: String = "books", edited: Bool = false
    ) -> SpokenWordBookItem {
        var item = SpokenWordBookItem(
            id: id, title: title, albumTitle: album, albumArtist: albumArtist, artist: artist,
            trackNumber: track, duration: 600, fileName: path ?? "/Books/纸灯记/\(id).mp3", sourceID: source
        )
        item.hasUserEditedMetadata = edited
        return item
    }

    private func book(_ items: [SpokenWordBookItem]) throws -> SpokenWordBook {
        let books = SpokenWordBookGrouping.books(from: items, catalogSourceIDs: [], chapterOrders: [:])
        #expect(books.count == 1)
        return try #require(books.first)
    }

    private func names(_ title: String = "纸灯记") -> SpokenWordBookNames {
        SpokenWordNaming.book(title: title, author: "刘示文", narrator: "演播甲")
    }

    private func name(
        _ title: String, number: Int, count: Int = 20, fileName: String? = nil, in book: SpokenWordBookNames? = nil
    ) -> SpokenWordChapterName? {
        SpokenWordNaming.chapter(
            SpokenWordChapterFacts(number: number, count: count, title: title, fileName: fileName), in: book ?? names()
        )
    }

    // MARK: One file per chapter

    @Test("序号、书名和促销尾注不在章节名里再写一遍,没有序号列的地方把序号写回来")
    func cleansWhatTheListAlreadyShows() {
        let cases: [(number: Int, title: String, name: String, line: String)] = [
            (1, "01-风起", "风起", "1. 风起"),
            (2, "02. 河岸来信", "河岸来信", "2. 河岸来信"),
            (3, "第3章 归途", "第3章 归途", "第3章 归途"),
            (4, "[04] - 第4章 灯塔", "第4章 灯塔", "第4章 灯塔"),
            (5, "5、尾声（限免礼包）", "尾声", "5. 尾声"),
            (6, "《纸灯记》第6集 夜航", "第6集 夜航", "第6集 夜航"),
            (7, "纸灯记 - 07 - 渡口", "渡口", "7. 渡口"),
            (15, "纸灯记 第十五回 归舟", "第十五回 归舟", "第十五回 归舟"),
            (16, "纸灯记（完结篇）", "纸灯记（完结篇）", "纸灯记（完结篇）"),
        ]
        for (number, title, expected, line) in cases {
            let result = name(title, number: number)
            #expect(result?.title == expected, "\(title)")
            #expect(result?.line == line, "\(title)")
        }
    }

    @Test("和位置对不上的数字、小数、区间和光秃秃的编号都照原样留着")
    func keepsNumbersThatAreNotTheIndex() {
        #expect(name("03 - 灯塔", number: 12)?.line == "03 - 灯塔")
        #expect(name("1.5 倍速的人生", number: 1)?.line == "1.5 倍速的人生")
        #expect(name("1-5 合集", number: 1)?.line == "1-5 合集")
        #expect(name("012", number: 12)?.line == "012")
        #expect(name("03 - 1984", number: 3)?.line == "3. 1984")
    }

    @Test("用空格分词的书名后面只隔一个空格时不拿掉:那是同一句话接着说")
    func keepsNamesThatOnlyStartLikeTheBook() {
        let kept = [
            ("Emma", "Emma Returns Home"), ("It", "It Was the Best Summer"), ("Spider-Man", "Man of Steel"),
            ("Catch-22", "Catch Me If You Can"), ("Emma", "Emma-Jane Arrives"), ("Spider", "Spider-Man Returns"),
            ("Emma", "Emma_Returns_Home"), ("Эмма", "Эмма возвращается домой"), ("Le Grand", "Le Grand Vol de nuit"),
            ("1984", "1984 Was a Hard Year"), ("Emma", "Emma 归来"),
            // 书名里词中间的连字符不是分隔符:半截书名后面就算有冒号也留着。
            ("Spider-Man", "Man: The Early Years"), ("Catch-22", "Catch - The Long Chase"),
        ]
        for (book, title) in kept {
            #expect(name(title, number: 5, in: names(book))?.line == title, "\(book): \(title)")
        }
        // 服务器给的名字也一样。
        let facts = SpokenWordChapterFacts(number: 5, count: 9, serverTitle: "Emma Returns Home", title: "track 5")
        #expect(SpokenWordNaming.chapter(facts, in: names("Emma"))?.title == "Emma Returns Home")
    }

    @Test("书名后面有分隔符、序号或章号时照旧拿掉,中文书名后面的空格也算")
    func stripsTheBookNameBeforeARealSeparator() {
        let stripped = [
            ("Emma", "Emma - The Ball", "The Ball"), ("Emma", "Emma: The Ball", "The Ball"),
            ("Emma", "Emma \u{2013} The Ball", "The Ball"), ("Emma", "Emma Chapter 5 The Ball", "Chapter 5 The Ball"),
            ("Emma", "Emma 05 - The Ball", "The Ball"), ("Emma", "Emma Prologue", "Prologue"),
            ("Emma", "Emma Part II", "Part II"), ("Эмма", "Эмма Глава первая", "Глава первая"),
            ("해리", "해리 제5장 숲", "제5장 숲"), ("Catch-22", "Catch-22 Chapter 5", "Chapter 5"),
            ("Spider-Man: Homecoming", "Homecoming - Finale", "Finale"),
            ("纸灯记-第一季", "纸灯记 第5集 归途", "第5集 归途"), ("三体 II", "三体 II 黑暗森林", "黑暗森林"),
            ("纸灯记", "纸灯记\u{2014}\u{2014}归途", "归途"),
        ]
        for (book, title, expected) in stripped {
            #expect(name(title, number: 5, in: names(book))?.title == expected, "\(book): \(title)")
        }
        #expect(name("Emma 5", number: 5, in: names("Emma"))?.title == SpokenWordNaming.numbered(5))
    }

    @Test("标签只是把书名又写一遍时用文件名,文件名也说不出是哪一章时写第几章")
    func tagsThatRepeatTheBookName() {
        let title = "纸灯记"
        #expect(name(title, number: 3, fileName: "/Books/纸灯记/03-灯塔.mp3")?.line == "3. 灯塔")
        #expect(name("《纸灯记》", number: 3, fileName: "/Books/纸灯记/纸灯记 第3集.m4b")?.title == "第3集")
        #expect(name("03-纸灯记", number: 3, fileName: "/Books/纸灯记/纸灯记.mp3")?.title == SpokenWordNaming.numbered(3))
        // 没有章节名时扫描给的「书名 + 第几个」也不算名字。
        #expect(name("纸灯记 03", number: 3)?.title == SpokenWordNaming.numbered(3))
        #expect(name(title, number: 3, fileName: "/x/3f2a9c4e5b6d7f8091a2b3c4.mp3")?.title == SpokenWordNaming.numbered(3))
        #expect(name(title, number: 3, fileName: "网盘\u{2215}灯塔.mp3")?.title == SpokenWordNaming.numbered(3))
        #expect(name(title, number: 3, fileName: "/Books/纸灯记/03.mp3")?.title == SpokenWordNaming.numbered(3))
        #expect(SpokenWordNaming.numbered(3).contains("3"))
        // 只有一个文件的书没有别的名字:那一行不写,让给作者。
        #expect(name(title, number: 1, count: 1, fileName: "/Books/纸灯记.m4b") == nil)
    }

    @Test("几个文件的标题全一样时那也不是章节名")
    func sharedTitleNamesNoChapter() throws {
        let book = try book((1...3).map {
            item("\($0)", "纸灯记全集 有声小说", track: $0, path: "/Books/纸灯记/0\($0) 第\($0)夜.mp3")
        })
        #expect(SpokenWordNaming.chapters(of: book).map(\.title) == ["01 第1夜", "02 第2夜", "03 第3夜"])
    }

    @Test("短篇集里和书同名的那一篇照写,好几章都只写着书名时才写第几章")
    func theStoryNamedAfterTheBook() throws {
        func titles(_ titles: [String], server: SpokenWordServerChapters? = nil) throws -> [String] {
            let book = try book(titles.enumerated().map {
                item("s\($0 + 1)", $1, track: $0 + 1, path: TingReaderAPIProtocol.trackPath(bookID: "b", chapterID: "\($0)", fileExtension: "mp3"))
            })
            return SpokenWordNaming.chapters(of: book, server: server).map(\.line)
        }
        #expect(try titles(["河岸来信", "灯塔", "纸灯记", "归舟"]) == ["河岸来信", "灯塔", "纸灯记", "归舟"])
        #expect(try titles(["01-河岸来信", "02-灯塔", "03-纸灯记"]) == ["1. 河岸来信", "2. 灯塔", "3. 纸灯记"])
        #expect(try titles(["风起", "纸灯记", "灯塔", "纸灯记"])
            == ["风起", SpokenWordNaming.numbered(2), "灯塔", SpokenWordNaming.numbered(4)])
        #expect(try titles(["01-纸灯记", "02-纸灯记"]) == [SpokenWordNaming.numbered(1), SpokenWordNaming.numbered(2)])
        #expect(try titles(["纸灯记", "纸灯记 2"]) == [SpokenWordNaming.numbered(1), SpokenWordNaming.numbered(2)])
        // 服务器写明第二章就叫这个:不拿标签里的「第2集」去换。
        let server = SpokenWordServerChapters(fileTitles: ["s1": "河岸", "s2": "纸灯记", "s3": "灯塔"])
        #expect(try titles(["第1集", "第2集", "第3集"], server: server) == ["河岸", "纸灯记", "灯塔"])

        // 锁屏上书名已经写着它,下面一行写作者;目录和队列里照写这一篇的名字。
        let collection = try book([item("x1", "河岸来信", track: 1), item("x2", "纸灯记", track: 2, path: "/Books/纸灯记/02.mp3")])
        let heard = playing("x2", in: collection)
        #expect(heard.title == "纸灯记" && heard.part == nil && heard.secondLine == "刘示文")
        #expect(heard.file?.line == "纸灯记")
        #expect(playing("x2", in: collection, marks: marks, at: 0).part == "第一章 来信")
    }

    // MARK: Who decides the name

    @Test("使用者改的名字最先,其次服务器,再是盖住整个文件的标记,最后才是标签")
    func precedence() {
        func title(saved: String? = nil, server: String? = nil, mark: String? = nil, edited: Bool = false) -> String? {
            SpokenWordNaming.chapter(.init(
                number: 2, count: 5, savedTitle: saved, serverTitle: server, markTitle: mark,
                title: "02_标签名", isTitleEdited: edited
            ), in: names())?.title
        }
        #expect(title() == "标签名")
        #expect(title(mark: "第二章 河岸") == "第二章 河岸")
        #expect(title(server: "第二章 渡口", mark: "第二章 河岸") == "第二章 渡口")
        #expect(title(server: "第二章 渡口", edited: true) == "标签名")
        // 自己写的名字一个字都不动,序号也留着。
        #expect(title(saved: " 02-我的叫法 ", server: "第二章 渡口", edited: true) == "02-我的叫法")
        // 服务器给的只是书名时不算。
        #expect(title(server: "纸灯记", mark: "第二章 河岸") == "第二章 河岸")
    }

    @Test("章节调过顺序后按新的位置认序号,名字里对不上的数字留着")
    func reorderedChapters() {
        let titles = ["01-风起", "02-河岸来信", "03-灯塔"]
        let moved = [titles[2], titles[0], titles[1]]
        #expect(titles.enumerated().compactMap { name($1, number: $0 + 1)?.line } == ["1. 风起", "2. 河岸来信", "3. 灯塔"])
        #expect(moved.enumerated().compactMap { name($1, number: $0 + 1)?.line } == ["03-灯塔", "01-风起", "02-河岸来信"])
    }

    @Test("Audiobookshelf 与 Ting Reader 的章节:路径只是编号,没有章节名就写第几章")
    func serverChapters() throws {
        let abs = try book([
            item("a1", "纸灯记 1", track: 1, path: AudiobookshelfAPIProtocol.trackPath(itemID: "b", kind: .file(ino: "1201"), fileExtension: "mp3")),
            item("a2", "第2集 归途", track: 2, path: AudiobookshelfAPIProtocol.trackPath(itemID: "b", kind: .file(ino: "1202"), fileExtension: "mp3")),
        ])
        #expect(SpokenWordNaming.chapters(of: abs).map(\.title) == [SpokenWordNaming.numbered(1), "第2集 归途"])
        let server = SpokenWordServerChapters(fileTitles: ["a1": "楔子"])
        #expect(SpokenWordNaming.chapters(of: abs, server: server).map(\.title) == ["楔子", "第2集 归途"])

        let ting = try book([
            item("t1", "001-纸船", track: 1, path: TingReaderAPIProtocol.trackPath(bookID: "b", chapterID: "901", fileExtension: "mp3")),
            item("t2", "纸灯记", track: 2, path: TingReaderAPIProtocol.trackPath(bookID: "b", chapterID: "902", fileExtension: "mp3")),
            item("t3", "纸灯记", track: 3, path: TingReaderAPIProtocol.trackPath(bookID: "b", chapterID: "903", fileExtension: "mp3")),
        ])
        #expect(SpokenWordNaming.chapters(of: ting).map(\.line)
            == ["1. 纸船", SpokenWordNaming.numbered(2), SpokenWordNaming.numbered(3)])

        // 曲库型服务器的 `/songs/<id>.mp3` 也一样。
        let facts = SpokenWordChapterFacts(
            item: item("s1", "纸灯记", track: 1, path: "/songs/77.mp3", source: "navidrome"),
            number: 1, count: 2, catalogSourceIDs: ["navidrome"]
        )
        #expect(SpokenWordNaming.chapter(facts, in: names())?.title == SpokenWordNaming.numbered(1))
    }

    // MARK: Now playing

    private let marks = [
        MediaChapter(startTime: 0, title: "第一章 来信"), MediaChapter(startTime: 200, title: "  "),
        MediaChapter(startTime: 400, title: "第三章 灯塔"),
    ]

    private func playing(
        _ id: String, in book: SpokenWordBook, title: String? = nil, marks: [MediaChapter] = [], at mark: Int? = nil,
        server: SpokenWordServerChapters? = nil, saved: [MediaChapter]? = nil
    ) -> SpokenWordPlayingNames {
        let title = title ?? book.items.first { $0.id == id }?.title ?? ""
        return SpokenWordNaming.playing(
            SpokenWordPlayingFile(itemID: id, title: title, duration: 600, marks: marks),
            currentMark: mark, in: book, server: server, saved: saved
        )
    }

    @Test("一个长文件的书:下面一行跟着章节标记走,没走进任何一章时写作者")
    func oneFileWithMarks() throws {
        let book = try book([item("whole", "纸灯记", track: 1, path: "/Books/纸灯记.m4b")])
        #expect(playing("whole", in: book, marks: marks).secondLine == "刘示文")
        #expect(playing("whole", in: book, marks: marks, at: 0).secondLine == "第一章 来信")
        #expect(playing("whole", in: book, marks: marks, at: 1).secondLine == SpokenWordNaming.numbered(2))
        #expect(playing("whole", in: book, marks: marks, at: 2).secondLine == "第三章 灯塔")
        #expect(playing("whole", in: book, marks: marks, at: 2).title == "纸灯记")
        // 小组件、菜单栏把章节写在前面;没有章节时大字就是书名,下面写作者。
        #expect(playing("whole", in: book, marks: marks, at: 2).itemTitle == "第三章 灯塔")
        #expect(playing("whole", in: book, marks: marks, at: 2).itemSubtitle == "纸灯记")
        #expect(playing("whole", in: book).itemTitle == "纸灯记")
        #expect(playing("whole", in: book).itemSubtitle == "刘示文")
    }

    @Test("几个文件、文件里还分章:文件名后面接着写章节,一个包着另一个时只写长的")
    func volumesWithMarks() throws {
        let book = try book([
            item("v1", "第一卷", track: 1), item("v2", "第二卷 灯塔来信", track: 2),
        ])
        #expect(playing("v1", in: book, marks: marks, at: 0).part == "第一卷 · 第一章 来信")
        #expect(playing("v1", in: book, marks: marks).part == "第一卷")
        let inner = [MediaChapter(startTime: 0, title: "灯塔来信"), MediaChapter(startTime: 300, title: "第二卷 灯塔来信 下")]
        #expect(playing("v2", in: book, marks: inner, at: 0).part == "第二卷 灯塔来信")
        #expect(playing("v2", in: book, marks: inner, at: 1).part == "第二卷 灯塔来信 下")
        // 「1」「2」这种标记到处都碰得上,不当成已经写过。
        let numbers = [MediaChapter(startTime: 0, title: "1"), MediaChapter(startTime: 300, title: "2")]
        #expect(playing("v1", in: book, marks: numbers, at: 1).part == "第一卷 · 2")
    }

    @Test("服务器的一章横跨几个文件时文件名和章节名都写,对得上一个文件时只写服务器的名字")
    func serverChapterAcrossFiles() throws {
        let book = try book([item("f1", "碟一", track: 1), item("f2", "碟二", track: 2)])
        let spanning = [MediaChapter(startTime: 0, title: "第三章 灯塔")]
        let server = SpokenWordServerChapters(chapters: spanning)
        #expect(playing("f2", in: book, marks: spanning, at: 0, server: server).part == "碟二 · 第三章 灯塔")
        let aligned = SpokenWordServerChapters(chapters: spanning, fileTitles: ["f2": "第三章 灯塔"])
        #expect(playing("f2", in: book, marks: spanning, at: 0, server: aligned).part == "第三章 灯塔")
        // 文件自带的整章标记说的就是这个文件。
        #expect(playing("f2", in: book, marks: spanning, at: 0).part == "第三章 灯塔")
    }

    @Test("锁屏写的章节名就是目录里正在放的那一行")
    func playingPartMatchesTheContents() throws {
        let titles = ["01-风起", "纸灯记", "第3章 归途", "纸灯记 04"]
        let book = try book(titles.enumerated().map {
            item("c\($0 + 1)", $1, track: $0 + 1, path: "/Books/纸灯记/\($0 + 1).mp3")
        })
        for entry in book.items {
            let rows = SpokenWordContentsPolicy.rows(
                book: book, currentItemID: entry.id, currentItemTitle: entry.title, position: 5, duration: 600,
                chapters: [], currentChapterIndex: nil
            )
            let current = try #require(rows.first { $0.isCurrent })
            let heard = playing(entry.id, in: book)
            #expect(heard.secondLine == current.line)
            #expect(heard.file?.title == current.title)
        }
        #expect(SpokenWordNaming.chapters(of: book).map(\.line)
            == ["1. 风起", SpokenWordNaming.numbered(2), "第3章 归途", SpokenWordNaming.numbered(4)])
    }

    @Test("每章换人读的书:书名和章节名不跟着这一章的演播变,只有演播那一行变")
    func bookNameDoesNotFollowTheReaderOfOneChapter() throws {
        let titles = ["《纸灯记》第1章 风起", "纸灯记", "《纸灯记》第3章 归途"]
        let files = ["a", "02-河岸来信", "c"]
        let book = try book(titles.indices.map { index in
            item("r\(index + 1)", titles[index], track: index + 1, album: "【演播甲】纸灯记",
                 artist: index < 2 ? "演播甲" : "演播乙", path: "/Books/纸灯记/\(files[index]).mp3")
        })
        let contents = SpokenWordNaming.chapters(of: book)
        #expect(contents.map(\.line) == ["第1章 风起", "2. 河岸来信", "第3章 归途"])
        for (entry, name) in zip(book.items, contents) {
            let heard = SpokenWordNaming.playing(
                SpokenWordPlayingFile(itemID: entry.id, title: entry.title, duration: 600),
                currentMark: nil, in: book, narrator: entry.artist
            )
            #expect(heard.title == SpokenWordNaming.title(of: book) && heard.title == "纸灯记")
            #expect(heard.part == name.line)
            #expect(heard.narrator == entry.artist)
        }
        // 只有正在听的这一章的演播和角标同名,别处写着的书名带角标,锁屏也带。
        let other = try self.book(titles.indices.map { index in
            item("q\(index + 1)", titles[index], track: index + 1, album: "【演播丙】纸灯记", artist: index == 2 ? "演播丙" : "演播甲")
        })
        let last = SpokenWordNaming.playing(
            SpokenWordPlayingFile(itemID: "q3", title: titles[2], duration: 600), currentMark: nil, in: other, narrator: "演播丙"
        )
        #expect(last.title == SpokenWordNaming.title(of: other))
        #expect(last.narrator == "演播丙")
    }

    @Test("书的章节标记用服务器的,文件自带的只在服务器没有、或只把整个文件当一章时用;播客用文件的")
    func whichMarksToUse() {
        let file = [MediaChapter(startTime: 0, title: "Track 1"), MediaChapter(startTime: 300, title: "Track 2")]
        let renamed = [MediaChapter(startTime: 0, title: "第一章 来信"), MediaChapter(startTime: 300, title: "第二章 灯塔")]
        let whole = [MediaChapter(startTime: 0, title: "整本")]
        #expect(SpokenWordNaming.marks(inFile: file, server: .init(chapters: renamed)) == renamed)
        #expect(SpokenWordNaming.marks(inFile: [], server: .init(chapters: renamed)) == renamed)
        #expect(SpokenWordNaming.marks(inFile: whole, server: .init(chapters: renamed)) == renamed)
        #expect(SpokenWordNaming.marks(inFile: file, server: .init(chapters: whole)) == file)
        #expect(SpokenWordNaming.marks(inFile: file, server: SpokenWordServerChapters()) == file)
        #expect(SpokenWordNaming.marks(inFile: file, server: nil) == file)
        #expect(SpokenWordNaming.marks(inFile: file, server: .init(chapters: renamed, isEpisode: true)) == file)
        #expect(SpokenWordNaming.marks(inFile: [], server: .init(chapters: renamed, isEpisode: true)) == renamed)
        // 锁住的那一章换了清单仍是同一个时间点。
        let finer = [0.0, 100, 200, 300, 400].map { MediaChapter(startTime: $0, title: "\($0)") }
        #expect(file.index(ofChapterAt: 1, in: finer) == 3)
        #expect(finer.index(ofChapterAt: 4, in: file) == 1)
        #expect(file.index(ofChapterAt: 5, in: finer) == nil)
        // 在服务器上只改了名字:条数没变,记着名字的地方也认得出。
        #expect(SpokenWordServerChapters(fileTitles: ["a": "旧名"]).fingerprint
            != SpokenWordServerChapters(fileTitles: ["a": "新名"]).fingerprint)
        #expect(SpokenWordServerChapters(chapters: file).fingerprint != SpokenWordServerChapters(chapters: renamed).fingerprint)
        #expect(SpokenWordServerChapters(chapters: file).fingerprint == SpokenWordServerChapters(chapters: file).fingerprint)
    }

    @Test("改过名字的章节锁屏和目录都用改后的")
    func renamedChapter() throws {
        let book = try book([item("c1", "01-风起", track: 1), item("c2", "02-灯塔", track: 2)])
        let saved = [MediaChapter(startTime: 0, title: "二、海边的灯塔")]
        #expect(playing("c2", in: book, marks: saved, at: 0, saved: saved).part == "二、海边的灯塔")
        #expect(SpokenWordNaming.chapters(of: book) { $0 == "c2" ? saved : nil }.map(\.title) == ["风起", "二、海边的灯塔"])
    }

    @Test("播客单集照原名写,署名是节目名,带章节时才有章节")
    func podcastEpisode() {
        let episode = SpokenWordNaming.playingEpisode(
            title: "03-夜航船", show: "夜航船", host: "主播甲", marks: marks, currentMark: 0
        )
        #expect(episode.title == "03-夜航船")
        #expect(episode.secondLine == "夜航船")
        #expect(episode.part == "第一章 来信")
        #expect(episode.itemTitle == "03-夜航船" && episode.itemSubtitle == "夜航船")
        // 主持人写在专辑那一格;和节目名一样、或者没有节目名时空着,不写两遍。
        #expect(episode.host == "主播甲" && episode.albumLine == "主播甲" && episode.detailLine == "主播甲")
        let bare = SpokenWordNaming.playingEpisode(title: "第1期", show: " ", host: "主播甲")
        #expect(bare.author == "主播甲" && bare.part == nil && bare.albumLine.isEmpty)
        #expect(SpokenWordNaming.playingEpisode(title: "第1期", show: "夜航船", host: " 夜航船 ").albumLine.isEmpty)
    }

    @Test("第三行:有声书有章节时是作者,没有章节时换成演播;专辑那一格是书名")
    func detailAndAlbumLines() throws {
        let book = try book([item("whole", "纸灯记", track: 1, path: "/Books/纸灯记.m4b")])
        let file = SpokenWordPlayingFile(itemID: "whole", title: "纸灯记", duration: 600, marks: marks)
        let heard = SpokenWordNaming.playing(file, currentMark: 0, in: book, narrator: "演播甲")
        #expect(heard.detailLine == "刘示文" && heard.albumLine == "纸灯记")
        let bare = SpokenWordNaming.playing(file, currentMark: nil, in: book, narrator: "演播甲")
        #expect(bare.detailLine == "演播甲" && bare.host == nil)
    }

    @Test("收听记录里只剩一条时,曲目号当作它在书里的位置")
    func recordedEntry() {
        let entry = SpokenWordNaming.recorded(title: "03-灯塔", bookTitle: "纸灯记", author: "刘示文", trackNumber: 3)
        #expect(entry.itemTitle == "3. 灯塔" && entry.itemSubtitle == "纸灯记")
        #expect(SpokenWordNaming.recorded(title: "03-灯塔", bookTitle: "纸灯记", author: nil).part == "03-灯塔")
        #expect(SpokenWordNaming.recorded(title: "纸灯记", bookTitle: "纸灯记", author: "刘示文").itemSubtitle == "刘示文")
        #expect(SpokenWordNaming.recorded(title: "灯塔", bookTitle: nil, author: nil).title == "灯塔")
    }

    @Test("收听记录里标题只是书名:一个文件的书写书名,几个文件的看文件名,不猜是第几章")
    func recordedEntryThatOnlyNamesTheBook() {
        func entry(_ title: String, album: String = "纸灯记", track: Int?, file: String?) -> SpokenWordPlayingNames {
            SpokenWordNaming.recorded(
                title: title, bookTitle: album, author: "刘示文", narrator: "演播甲", trackNumber: track, fileName: file
            )
        }
        // 服务器给只有一个文件的书也记曲目号 1。
        let abs = AudiobookshelfAPIProtocol.trackPath(itemID: "b", kind: .file(ino: "1201"), fileExtension: "m4b")
        for file in [abs, nil, "/Books/纸灯记.m4b", "/Books/paper-lamp-unabridged.m4b"] {
            let whole = entry("纸灯记", track: 1, file: file)
            #expect(whole.itemTitle == "纸灯记" && whole.part == nil, "\(file ?? "nil")")
            #expect(whole.itemSubtitle == "刘示文")
        }
        #expect(entry("纸灯记", track: 2, file: "/Books/纸灯记/02-河岸来信.mp3").itemTitle == "2. 河岸来信")
        #expect(entry("纸灯记", track: 1, file: "/Books/纸灯记/01-风起.mp3").itemTitle == "1. 风起")
        #expect(entry("纸灯记", track: 7, file: abs).itemTitle == "纸灯记")
        // 演播的角标和锁屏上一样拿掉,章节名里认得出书名。
        let badge = entry("《纸灯记》第3章 归途", album: "【演播甲】纸灯记", track: 3, file: "/Books/纸灯记/c.mp3")
        #expect(badge.itemTitle == "第3章 归途" && badge.title == "纸灯记")
        // 自己改过的章节名在记录里也用改后的。
        let saved = SpokenWordNaming.recorded(
            title: "02-灯塔", bookTitle: "纸灯记", author: "刘示文", trackNumber: 2, duration: 600,
            saved: [MediaChapter(startTime: 0, title: "二、海边的灯塔")]
        )
        #expect(saved.itemTitle == "二、海边的灯塔")
    }

    // MARK: Book and author line

    @Test("书名开头和作者、演播同名的角标拿掉,别的角标留着;归书用的原书名不动")
    func bookTitleBadges() throws {
        let book = try book((1...2).map {
            item("b\($0)", "第\($0)集", track: $0, album: "【纸灯剧场】【刘示文】24个提姆", artist: "纸灯剧场")
        })
        #expect(book.title == "【纸灯剧场】【刘示文】24个提姆")
        #expect(SpokenWordNaming.title(of: book) == "24个提姆")
        let names = SpokenWordNaming.book(book)
        #expect(names.title == "24个提姆" && names.author == "刘示文" && names.narrator == "纸灯剧场")
        #expect(names.credit == "刘示文 · 纸灯剧场")
        // 再走一遍不会接着往下剥。
        #expect(SpokenWordNaming.book(title: names.title, author: "刘示文", narrator: "纸灯剧场").title == "24个提姆")
        #expect(SpokenWordNaming.book(title: "【精校版】雾港", author: "刘试欣").title == "【精校版】雾港")
        // 书目文件里才写着的演播也认,作者以书目文件为准。
        let metadata = SpokenWordBookMetadata(authors: ["艾达·示例"], narrators: ["夜读社"])
        let known = SpokenWordNaming.book(title: "【夜读社】雾港", author: "夜读", metadata: metadata)
        #expect(known.title == "雾港" && known.author == "艾达·示例" && known.narrator == "夜读社")
    }

    @Test("同一个人不写两遍,西文名字用逗号隔开")
    func creditLine() {
        #expect(SpokenWordNaming.book(title: "雾港", author: "刘试欣", narrator: "刘试欣").credit == "刘试欣")
        #expect(SpokenWordNaming.book(title: "雾港", author: "刘试欣；陈样例").author == "刘试欣、陈样例")
        #expect(SpokenWordNaming.book(title: "Dustmere", author: "Jane Testwell; Mark Sample").author == "Jane Testwell, Mark Sample")
        #expect(SpokenWordNaming.book(title: "雾港", author: nil).credit == nil)
    }

    @Test("每个文件都写着同一个带编号的书名时,编号是书名的一部分;一集一个号的照旧去掉")
    func numberedBookTitles() throws {
        let volume = try book((1...2).map { item("p\($0)", "第\($0)集", track: $0, album: "雾港 Part 2") })
        #expect(volume.title == "雾港")
        #expect(SpokenWordNaming.title(of: volume) == "雾港 Part 2")
        let numbered = try book((1...2).map { item("n\($0)", "第\($0)集", track: $0, album: "雾港 第0\($0)集") })
        #expect(SpokenWordNaming.title(of: numbered) == "雾港")
    }

    // MARK: Where the names go

    @Test("在听的书小组件写界面上的书名,Siri 按界面上的和标签里的书名都找得到")
    func shelfEntryAndSiri() throws {
        let book = try book((1...2).map {
            item("w\($0)", "第\($0)集", track: $0, album: "【纸灯剧场】24个提姆", artist: "纸灯剧场")
        })
        let entry = SpokenWordWidgetPolicy.shelfEntry(for: book, coverImageName: nil)
        #expect(entry.title == "24个提姆" && entry.author == "刘示文")
        let siri = try #require(SiriListeningCatalog.namedItems(books: [book]).first)
        #expect(siri.name == "24个提姆")
        #expect(siri.aliases.contains("【纸灯剧场】24个提姆") && siri.aliases.contains("24个提姆 刘示文"))
    }

    @Test("书页按同一份名字排,第一部、第二部仍提成组头")
    func bookPageUsesTheSameNames() throws {
        let titles = ["01-《纸灯记》第一部 第1集 风起", "02-《纸灯记》第一部 第2集 灯塔",
                      "03-《纸灯记》第二部 第1集 归舟", "04-《纸灯记》第二部 第2集 尾声"]
        let book = try book(titles.enumerated().map { item("d\($0 + 1)", $1, track: $0 + 1) })
        let names = SpokenWordNaming.chapters(of: book)
        #expect(names.map(\.line) == ["第一部 第1集 风起", "第一部 第2集 灯塔", "第二部 第1集 归舟", "第二部 第2集 尾声"])
        let page = SpokenWordChapterPresentation.present(names: names)
        #expect(page.map(\.displayTitle) == ["第1集 风起", "第2集 灯塔", "第1集 归舟", "第2集 尾声"])
        #expect(page.map(\.volumeHeader) == ["第一部", nil, "第二部", nil])
    }

    @Test("没写名字的章节标记在书页、睡眠定时、书签和章节按钮上也按第几章来叫")
    func unnamedMarksEverywhere() {
        let expected = ["第一章 来信", SpokenWordNaming.numbered(2), "第三章 灯塔"]
        let rows = SpokenWordSingleFileChapterPolicy.rows(
            from: marks, totalDuration: 600, activeChapterIndex: 1, isFinished: false
        )
        #expect(rows.map(\.chapter.title) == expected)
        #expect(SpokenWordSleepChapter.choices(songID: "s", title: "纸灯记", chapters: marks).map(\.title) == expected)
        #expect(SpokenWordNaming.mark(at: 1, in: marks)?.title == SpokenWordNaming.numbered(2))
        #expect(SpokenWordNaming.mark(at: 1, in: marks)?.startTime == 200)
        #expect(SpokenWordNaming.mark(at: nil, in: marks) == nil && SpokenWordNaming.mark(at: 3, in: marks) == nil)
        // 唯一一个标记又没写名字:没有可写的,睡眠定时写这个文件的名字。
        let blank = [MediaChapter(startTime: 0, title: " ")]
        #expect(SpokenWordNaming.mark(at: 0, in: blank) == nil)
        #expect(SpokenWordSleepChapter.choices(songID: "s", title: "纸灯记", chapters: blank).map(\.title) == ["纸灯记"])
    }
}
