import Foundation
import Testing
@testable import PrimuseKit

/// U12:音乐源文件页从曲库目录答的三样与模型在内存里时按这个源的可见歌曲算的相同 —— 各目录(含子目录)的歌数
/// (`LibraryIndex(songPaths:countsFolders: true)`)、列出来的文件各是哪几首(`songsByPath`,库内顺序)、「播放这个文件夹」
/// 的队列(`songs(underFolder:)`)。随机曲库的怪路径:空、`a//b`、相对路径、`nfs::`、网址;有停用的源与没有两种。
@Suite("Library catalog source file page")
struct LibraryCatalogSourceFilesTests {
    @Test("Two paths with the same visible spelling keep their own rows and count separately toward the limit")
    func separateFileSpellings() throws {
        let temporary = try TemporaryCatalog()
        let paths = ["/Music/Caf\u{e9}.flac", "/Music/Cafe\u{301}.flac"]
        for (i, path) in paths.enumerated() {
            let song = Song(id: "track-\(i)", title: "Track \(i)", fileFormat: .flac, filePath: path, sourceID: "nas")
            try temporary.catalog.apply(upserts: [song])
        }
        for (i, path) in paths.enumerated() {
            let catalog = temporary.catalog
            let single = try #require(try catalog.songs(sourceID: "nas", filePaths: [path, path]))
            #expect(single.map(\.id) == ["track-\(i)"])
            let pair = [path, paths[1 - i]]
            let both = try #require(try catalog.songs(sourceID: "nas", filePaths: pair))
            #expect(Set(both.map(\.id)) == ["track-0", "track-1"])
            #expect(try catalog.songs(sourceID: "nas", filePaths: pair, limit: 1) == nil)
        }
    }

    private static func visibleSongs(_ catalog: LibraryCatalog, _ sourceID: String) throws -> [Song] {
        let rowids = try catalog.rowList(LibrarySongScope(sourceID: sourceID)).rowids
        var songs: [Song] = []
        var start = 0
        while start < rowids.count {
            let end = min(rowids.count, start + LibraryScale.maxMaterializedRows)
            songs += try catalog.songs(rowids: rowids[start..<end])
            start = end
        }
        return songs
    }

    /// 同 `SourceFilesModel.songs(underFolder:)`。
    private static func underFolder(_ songs: [Song], _ path: String) -> [String] {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        let isRoot = path == "/" || path.isEmpty
        return Dictionary(grouping: songs, by: \.filePath)
            .filter { isRoot || $0.key.hasPrefix(prefix) }
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .flatMap(\.value)
            .map(\.id)
    }

    @Test("Folder counts, the songs of listed files and folder queues equal the in-memory index", arguments: [UInt64(4), 29])
    func matchesTheInMemoryIndex(seed: UInt64) throws {
        for disabled in [Set<String>(), ["src-smb"]] {
            let temporary = try LibraryCatalogBrowseOrderTests.makeCatalog(seed: seed, count: 500, disabled: disabled)
            let catalog = temporary.catalog
            for sourceID in ["src-smb", "src-nas", "src-webdav", "src-サーバ", "no-such-source"] {
                let context = "seed \(seed) disabled \(disabled.sorted()) source \(sourceID)"
                let songs = try Self.visibleSongs(catalog, sourceID)
                if disabled.contains(sourceID) || sourceID == "no-such-source" { #expect(songs.isEmpty, "\(context)") }
                let paths = songs.map(\.filePath)

                // 各目录的歌数:每条路径的每一级上级,外加几条对不上的。
                let expected = SourceFileBrowserPolicy.LibraryIndex(songPaths: paths, countsFolders: true)
                let counted = try catalog.sourceFolderSongCounts(sourceID: sourceID)
                var folders: Set<String> = ["/", "", "/abs", "/abs/", "Music", "Music/", "a", "a/", "/nowhere", "nfs::server"]
                for path in paths { folders.formUnion(SourceFileBrowserPolicy.LibraryIndex.enclosingFolders(of: path)) }
                for folder in folders {
                    #expect(counted.songCount(inFolder: folder) == expected.songCount(inFolder: folder), "\(context): \(folder)")
                }

                // 列出来的文件:一部分歌的路径、一个对不上的。
                let listed = Array(Set(paths.enumerated().filter { $0.offset % 3 == 0 }.map(\.element))) + ["/no/such/file.flac"]
                let byPath = Dictionary(grouping: songs, by: \.filePath)
                let answer = try #require(try catalog.songs(sourceID: sourceID, filePaths: listed), "\(context)")
                let answered = Dictionary(grouping: answer, by: \.filePath)
                for path in listed {
                    #expect(answered[path]?.map(\.id) == byPath[path]?.map(\.id), "\(context): file \(path)")
                }
                #expect(answer.map(\.id) == songs.filter { Set(listed).contains($0.filePath) }.map(\.id), "\(context): library order")
                if answer.count > 1 {
                    #expect(try catalog.songs(sourceID: sourceID, filePaths: listed, limit: 1) == nil, "\(context): past the limit")
                }
                #expect(try catalog.songs(sourceID: sourceID, filePaths: [String]()) == [], "\(context): nothing listed")

                // 「播放这个文件夹」。
                for folder in ["/", "", "Music", "Music/某首歌", "/abs", "/abs/path", "a", "a/", "nfs::server", "/nowhere"] {
                    let rowids = try #require(try catalog.sourceFolderQueueRowids(sourceID: sourceID, folder: folder))
                    #expect(try catalog.songs(rowids: rowids).map(\.id) == Self.underFolder(songs, folder), "\(context): queue \(folder)")
                }
                if songs.count > 1 {
                    #expect(try catalog.sourceFolderQueueRowids(sourceID: sourceID, folder: "/", limit: 1) == nil, "\(context)")
                }
            }
        }
    }
}
