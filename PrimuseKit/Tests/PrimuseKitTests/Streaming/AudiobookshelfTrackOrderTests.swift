import Foundation
import Testing
@testable import PrimuseKit

@Suite("Audiobookshelf track order")
struct AudiobookshelfTrackOrderTests {
    private static func file(
        _ name: String, index: Int, track: Int? = nil, disc: Int? = nil, relPath: String? = nil, ino: String? = nil
    ) -> AudiobookshelfAudioFile {
        AudiobookshelfAudioFile(
            ino: ino ?? "ino-\(name)", index: index, duration: 60, fileExtension: "mp3",
            fileName: name, relPath: relPath, trackNumber: track, discNumber: disc
        )
    }

    /// #573：文件名 001–012 排好，标签里的曲号都是 1，服务端按文件名编好 index、但列表里的先后是乱的；
    /// 文件的 ino（拼进曲库路径的那串数字）和章节先后毫无关系。
    private static func issueBookJSON(count: Int = 12) -> [String: Any] {
        let shuffled = (1...count).map { ($0 * 7) % count + 1 }
        let files: [[String: Any]] = shuffled.map { number in
            let name = String(format: "%03d", number)
            return [
                "ino": String(9_000_000 - number * 37 % 101 * 1_000 - number),
                "index": number,
                "duration": 600.0,
                "trackNumFromMeta": 1,
                "metadata": ["filename": "\(name).mp3", "relPath": "\(name).mp3", "ext": ".mp3", "size": 1000 + number],
                "metaTags": ["tagTitle": "三体"],
            ]
        }
        return [
            "id": "li_book", "libraryId": "lib_books", "mediaType": "book",
            "media": [
                "duration": Double(count) * 600,
                "metadata": ["title": "三体", "authors": [["id": "au_1", "name": "刘慈欣"]]],
                "audioFiles": files,
            ],
        ]
    }

    @Test func serverIndexDecidesTheOrderAndTheTrackNumbersEvenWhenTagsRepeat() throws {
        let item = try #require(AudiobookshelfCatalogItem(json: Self.issueBookJSON()))
        let expected = (1...12).map { String(format: "%03d.mp3", $0) }
        #expect(item.audioFiles.map(\.fileName) == expected)
        let songs = item.makeSongs(sourceID: "abs")
        #expect(songs.map(\.trackNumber) == Array(1...12))
        #expect(songs.allSatisfy { $0.discNumber == nil })
        // 整本书的时间轴（进度、章节换算）与列表同一个先后。
        #expect(item.tracks.map(\.ino) == item.audioFiles.map(\.ino))

        // 有声书页、文件夹页、专辑式列表排出来都是 001…012，不再按 ino 或乱序。
        let ids = songs.map(\.id)
        let books = SpokenWordBookGrouping.books(from: songs.map { SpokenWordBookItem(song: $0) }, catalogSourceIDs: [])
        #expect(books.count == 1)
        #expect(books.first?.items.map(\.id) == ids)
        #expect(AlbumTrackOrder.sorted(songs.reversed()).map(\.id) == ids)
        let folder = LibraryFolderTrackOrder.sorted(songs.reversed(), catalogSourceIDs: [], spokenWordSongIDs: Set(ids))
        #expect(folder.map(\.id) == ids)
        #expect(LibraryFolderTrackOrder.sorted(songs.reversed(), catalogSourceIDs: []).map(\.id) == ids)
    }

    @Test func tagNumbersThatContradictTheServerOrderAreRenumbered() {
        let files = [
            Self.file("c.mp3", index: 3, track: 1, disc: 1),
            Self.file("a.mp3", index: 1, track: 3, disc: 1),
            Self.file("b.mp3", index: 2, track: 2, disc: 2),
        ]
        let ordered = AudiobookshelfTrackOrder.ordered(files)
        #expect(ordered.map(\.fileName) == ["a.mp3", "b.mp3", "c.mp3"])
        let numbers = AudiobookshelfTrackOrder.numbers(for: ordered)
        #expect(numbers.map { $0.track } == [1, 2, 3])
        // 带过碟号的记成第 1 碟，曲库里原来存的第 2 碟会被这次刷新盖掉。
        #expect(numbers.map { $0.disc } == [1, 1, 1])
    }

    @Test func tagNumbersThatAgreeWithTheServerOrderAreKeptPerDisc() {
        let ordered = AudiobookshelfTrackOrder.ordered([
            Self.file("CD2/01.mp3", index: 3, track: 1, disc: 2),
            Self.file("CD1/01.mp3", index: 1, track: 1, disc: 1),
            Self.file("CD1/02.mp3", index: 2, track: 2, disc: 1),
        ])
        #expect(ordered.map(\.fileName) == ["CD1/01.mp3", "CD1/02.mp3", "CD2/01.mp3"])
        let numbers = AudiobookshelfTrackOrder.numbers(for: ordered)
        #expect(numbers.map { $0.track } == [1, 2, 1])
        #expect(numbers.map { $0.disc } == [1, 1, 2])
    }

    @Test func withoutServerIndexesDiscAndTrackOrderTheFiles() {
        let ordered = AudiobookshelfTrackOrder.ordered([
            Self.file("z.mp3", index: 0, track: 1, disc: 2),
            Self.file("y.mp3", index: 0, track: 2),
            Self.file("x.mp3", index: 0, track: 1),
        ])
        #expect(ordered.map(\.fileName) == ["x.mp3", "y.mp3", "z.mp3"])
        #expect(AudiobookshelfTrackOrder.numbers(for: ordered).map { $0.track } == [1, 2, 1])
    }

    @Test func withoutIndexesOrUsableTagsFileNamesGoInNaturalOrder() {
        let ordered = AudiobookshelfTrackOrder.ordered([
            Self.file("10.mp3", index: 0, track: 1),
            Self.file("2.mp3", index: 0, track: 1),
            Self.file("099.mp3", index: 0),
            Self.file("001.mp3", index: 0),
        ])
        #expect(ordered.map(\.fileName) == ["001.mp3", "2.mp3", "10.mp3", "099.mp3"])
        #expect(AudiobookshelfTrackOrder.numbers(for: ordered).map { $0.track } == [1, 2, 3, 4])
        #expect(AudiobookshelfTrackOrder.numbers(for: ordered).allSatisfy { $0.disc == nil })

        // 子文件夹也按数字比：CD2 在 CD10 前面；同名的保持服务端给的先后。
        let folders = AudiobookshelfTrackOrder.ordered([
            Self.file("01.mp3", index: 0, relPath: "CD10/01.mp3", ino: "a"),
            Self.file("01.mp3", index: 0, relPath: "CD2/01.mp3", ino: "b"),
            Self.file("same.mp3", index: 0, ino: "c"),
            Self.file("same.mp3", index: 0, ino: "d"),
        ])
        #expect(folders.map(\.ino) == ["b", "a", "c", "d"])
    }

    @Test func aMissingOrRepeatedIndexFallsBackForTheWholeBook() {
        let missing = AudiobookshelfTrackOrder.ordered([
            Self.file("b.mp3", index: 2),
            Self.file("c.mp3", index: 0),
            Self.file("a.mp3", index: 1),
        ])
        #expect(missing.map(\.fileName) == ["a.mp3", "b.mp3", "c.mp3"])
        let repeated = AudiobookshelfTrackOrder.ordered([
            Self.file("2.mp3", index: 1),
            Self.file("10.mp3", index: 1),
        ])
        #expect(repeated.map(\.fileName) == ["2.mp3", "10.mp3"])
    }

    @Test func aSingleFileKeepsItsTagNumber() {
        let only = [Self.file("book.m4b", index: 1, track: 4, disc: 1)]
        #expect(AudiobookshelfTrackOrder.ordered(only) == only)
        let numbers = AudiobookshelfTrackOrder.numbers(for: only)
        #expect(numbers.map { $0.track } == [4])
        #expect(numbers.map { $0.disc } == [1])
        #expect(AudiobookshelfTrackOrder.numbers(for: [Self.file("book.m4b", index: 1)]).map { $0.track } == [1])
    }
}
