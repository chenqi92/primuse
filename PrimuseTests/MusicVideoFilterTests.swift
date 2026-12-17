import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// MV 页的曲风、地区筛选:在真的曲库上归类,筛出来的就是菜单上写的那几支。
@MainActor
final class MusicVideoFilterTests: XCTestCase {
    private func song(_ id: String, _ title: String, _ artist: String, genre: String?) -> Song {
        Song(id: id, title: title, albumTitle: "Album", artistName: artist, duration: 200, fileFormat: .flac,
             filePath: "/Music/\(id).flac", sourceID: "local", genre: genre)
    }

    private func video(_ path: String, genre: String? = nil) -> Song {
        var song = Song(id: path, title: ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
                        duration: 0, fileFormat: .mp3, filePath: path, sourceID: "local", genre: genre)
        song.mvPath = path
        return song
    }

    func testFiltersListWhatTheMenuCounts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MusicLibrary(storageDirectory: root)
        library.addSongs([
            song("1", "试听歌", "陈试声", genre: "华语说唱"), song("2", "First Sample", "Nora Sample", genre: "Pop"),
            song("3", "Second Sample", "Nora Sample", genre: "Pop"), song("4", "Third Sample", "Nora Sample", genre: "Pop"),
            video("/MV/陈试声 - 试听歌.mkv"), video("/MV/Nora Sample - First Sample (Official Music Video).mp4", genre: "Music"),
            video("/MV/林小测-某首歌-粤语.mkv", genre: "Cantopop"), video("/MV/clip 01.mkv"),
        ])
        await library.waitForPendingIndex()
        for _ in 0..<500 where library.readableCatalogReader == nil { try await Task.sleep(for: .milliseconds(20)) }
        let answer = await MusicVideoCatalogSource.read(in: library)
        let songs = try XCTUnwrap(answer.songs)
        XCTAssertEqual(songs.count, 4)
        let classified = await MusicVideoCatalogSource.classifications(in: library)
        let found = try XCTUnwrap(classified)
        XCTAssertEqual(found["/MV/陈试声 - 试听歌.mkv"]?.styles, [.hipHop])
        XCTAssertEqual(found["/MV/Nora Sample - First Sample (Official Music Video).mp4"]?.region, .western)
        XCTAssertEqual(found["/MV/clip 01.mkv"]?.styles, [])
        XCTAssertNil(found["/MV/clip 01.mkv"]?.region)

        for filter in [MusicVideoFilter(), .init(style: .value(.pop)), .init(region: .value(.chinese)), .init(region: .unclassified)] {
            let options = MusicVideoFilterOptions(songs.map { found[$0.id] ?? .unclassified }, filter: filter)
            XCTAssertTrue(options.offersStyles && options.offersRegions)
            for option in options.styles {
                let shown = MusicVideoLibraryView.filtered(
                    songs, by: MusicVideoFilter(style: option.choice, region: filter.region), classifications: found
                )
                XCTAssertEqual(shown.count, option.count, "\(option.choice)")
            }
        }
        // 粤语也是华语;没算好归类之前不筛。
        let chinese = MusicVideoFilter(region: .value(.chinese))
        XCTAssertEqual(MusicVideoLibraryView.filtered(songs, by: chinese, classifications: found).count, 2)
        XCTAssertEqual(MusicVideoLibraryView.filtered(songs, by: chinese, classifications: nil).count, 4)
        // 归类只用来浏览,不进歌曲的流派字段。
        XCTAssertNil(library.storedSong(id: "/MV/陈试声 - 试听歌.mkv")?.genre)
    }

    func testEveryFilterTitleIsLocalized() {
        func check<Value: MusicVideoFilterValue>(_ values: [Value]) {
            let choices = [MusicVideoFilter.Choice<Value>.any, .unclassified] + values.map(MusicVideoFilter.Choice.value)
            for key in choices.map(\.titleKey) + [Value.menuTitleKey] {
                XCTAssertNotEqual(String(localized: String.LocalizationValue(key)), key)
            }
        }
        check(MusicVideoStyle.allCases)
        check(MusicVideoRegion.allCases)
    }

    /// 标签在画面后面:只按偏移取那一小段。别的格式不多读一次。
    nonisolated func testMatroskaGenreReadsOnlyTheTags() async throws {
        func element(_ id: [UInt8], _ body: Data) -> Data {
            Data(id) + Data([0x01]) + withUnsafeBytes(of: UInt64(body.count).bigEndian) { Data($0.dropFirst()) } + body
        }
        func position(_ value: Int) -> Data { withUnsafeBytes(of: UInt64(value).bigEndian) { Data($0) } }
        func seek(_ id: [UInt8], _ offset: Int) -> Data {
            element([0x4D, 0xBB], element([0x53, 0xAB], Data(id)) + element([0x53, 0xAC], position(offset)))
        }
        let tracksID: [UInt8] = [0x16, 0x54, 0xAE, 0x6B], tagsID: [UInt8] = [0x12, 0x54, 0xC3, 0x67]
        let tracks = element(tracksID, element([0xAE], element([0xD7], Data([1])) + element([0x83], Data([1]))))
        let media = element([0x1F, 0x43, 0xB6, 0x75], Data(repeating: 0, count: 2_000_000))
        let tag = element([0x67, 0xC8], element([0x45, 0xA3], Data("GENRE".utf8)) + element([0x44, 0x87], Data("民谣".utf8)))
        let indexSize = element([0x11, 0x4D, 0x9B, 0x74], seek(tracksID, 0) + seek(tagsID, 0)).count
        let index = element([0x11, 0x4D, 0x9B, 0x74], seek(tracksID, indexSize) + seek(tagsID, indexSize + tracks.count + media.count))
        let file = element([0x1A, 0x45, 0xDF, 0xA3], Data())
            + element([0x18, 0x53, 0x80, 0x67], index + tracks + media + element(tagsID, element([0x73, 0x73], tag)))
        let bytes = FetchedBytes(file)
        let genre = await FileMetadataReader.matroskaGenre(
            fileExtension: "mka", head: file.prefix(4_096), fileSize: Int64(file.count), fetch: { bytes.read($0, $1) }
        )
        XCTAssertEqual(genre, "民谣")
        XCTAssertLessThan(bytes.count, 4_096)
        let untouched = FetchedBytes(file)
        let other = await FileMetadataReader.matroskaGenre(
            fileExtension: "mp4", head: file.prefix(4_096), fileSize: Int64(file.count), fetch: { untouched.read($0, $1) }
        )
        XCTAssertNil(other)
        XCTAssertEqual(untouched.count, 0)
    }

    /// 一份文件,记下被取走了多少字节。
    private final class FetchedBytes: @unchecked Sendable {
        private let file: Data
        private let lock = NSLock()
        private var total = 0

        init(_ file: Data) { self.file = file }
        var count: Int { lock.withLock { total } }

        func read(_ offset: Int64, _ count: Int64) -> Data {
            lock.withLock { total += Int(count) }
            return file.subdata(in: Int(offset)..<Int(offset + count))
        }
    }
}
