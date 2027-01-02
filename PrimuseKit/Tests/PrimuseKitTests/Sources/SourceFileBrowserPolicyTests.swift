import Foundation
import Testing
@testable import PrimuseKit

@Suite("Source file browser")
struct SourceFileBrowserPolicyTests {
    private func file(_ name: String, in folder: String = "/音乐", size: Int64 = 1) -> SourceFileBrowserPolicy.Entry {
        .init(name: name, path: folder + "/" + name, isDirectory: false, size: size, modifiedDate: nil)
    }

    private func folder(_ name: String, in parent: String = "/音乐") -> SourceFileBrowserPolicy.Entry {
        .init(name: name, path: parent + "/" + name, isDirectory: true, size: 0, modifiedDate: nil)
    }

    @Test("File sources open the file page; servers and Apple Music do not")
    func browsableTypes() {
        #expect(SourceFileBrowserPolicy.browsesFiles(.synology))
        #expect(SourceFileBrowserPolicy.browsesFiles(.smb))
        #expect(SourceFileBrowserPolicy.browsesFiles(.upnp))
        #expect(SourceFileBrowserPolicy.browsesFiles(.baiduPan))
        #expect(SourceFileBrowserPolicy.browsesFiles(.local))
        #expect(!SourceFileBrowserPolicy.browsesFiles(.navidrome))
        #expect(!SourceFileBrowserPolicy.browsesFiles(.synologyAudioStation))
        #expect(!SourceFileBrowserPolicy.browsesFiles(.appleMusic))
        #expect(!SourceFileBrowserPolicy.browsesFiles(.appleMusicLibrary))
    }

    @Test("Folders and songs sort naturally; system folders and dot files stay hidden")
    func groupingAndOrder() {
        let listing = SourceFileBrowserPolicy.listing(of: [
            file("10 某首歌.flac"), file("2 灯塔.mp3"), folder("陈试声"), folder("@eaDir"),
            folder("#recycle"), file(".DS_Store"), folder("测试五人"), file("notes.txt"),
        ])
        #expect(listing.folders.map(\.name) == ["测试五人", "陈试声"].sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        #expect(listing.audioFiles.map(\.entry.name) == ["2 灯塔.mp3", "10 某首歌.flac"])
        #expect(listing.audioFiles.map(\.format) == [.mp3, .flac])
        #expect(listing.otherFileCount == 1)
    }

    @Test("Lyrics and covers attach to the song with the same name")
    func sidecarsAttach() throws {
        let listing = SourceFileBrowserPolicy.listing(of: [
            file("纸船.flac"), file("纸船.lrc"), file("纸船.TTML"), file("纸船-cover.jpg"),
            file("某首歌.m4a"), file("cover.jpg"), file("某首歌.txt"),
        ])
        let zhichuan = try #require(listing.audioFiles.first { $0.entry.name == "纸船.flac" })
        #expect(zhichuan.lyrics.map(\.name) == ["纸船.lrc", "纸船.TTML"])
        #expect(zhichuan.cover?.name == "纸船-cover.jpg")
        let mouge = try #require(listing.audioFiles.first { $0.entry.name == "某首歌.m4a" })
        #expect(mouge.lyrics.isEmpty)
        #expect(mouge.cover == nil)
        // cover.jpg 是文件夹封面、某首歌.txt 不是歌词扩展名:都算其他文件。
        #expect(listing.otherFileCount == 2)
    }

    @Test("Same-name songs in two formats both show the shared lyrics")
    func sharedLyrics() {
        let listing = SourceFileBrowserPolicy.listing(of: [
            file("纸船.flac"), file("纸船.mp3"), file("纸船.lrc"),
        ])
        #expect(listing.audioFiles.allSatisfy { $0.lyrics.map(\.name) == ["纸船.lrc"] })
        #expect(listing.otherFileCount == 0)
    }

    @Test("Library index counts songs under every enclosing folder")
    func libraryIndexCounts() {
        let index = SourceFileBrowserPolicy.LibraryIndex(songPaths: [
            "/音乐/华语/陈试声/纸船.flac",
            "/音乐/华语/陈试声/某首歌.flac",
            "/音乐/华语/测试五人/试听歌.mp3",
            "/音乐/古典/cd.ape", "/音乐/古典/cd.ape",
        ], countsFolders: true)
        #expect(index.songCount(inFolder: "/音乐/华语/陈试声") == 2)
        #expect(index.songCount(inFolder: "/音乐/华语/") == 3)
        #expect(index.songCount(inFolder: "/音乐") == 5)
        #expect(index.songCount(inFolder: "/") == 5)
        #expect(index.songCount(inFolder: "/音乐/摇滚") == 0)
        #expect(index.songCount(forFile: "/音乐/古典/cd.ape") == 2)
        #expect(index.songCount(forFile: "/音乐/古典/other.ape") == 0)
    }

    @Test("Bucket-relative paths count toward their folders and the root")
    func libraryIndexWithoutLeadingSlash() {
        let index = SourceFileBrowserPolicy.LibraryIndex(songPaths: ["Music/Jazz/a.flac", "b.flac"], countsFolders: true)
        #expect(index.songCount(inFolder: "Music/Jazz") == 1)
        #expect(index.songCount(inFolder: "Music") == 1)
        #expect(index.songCount(inFolder: "") == 2)
    }

    @Test("ID-addressed sources only match whole file identifiers")
    func opaqueIndex() {
        let index = SourceFileBrowserPolicy.LibraryIndex(songPaths: ["fid-123", "fid-456"], countsFolders: false)
        #expect(index.songCount(forFile: "fid-123") == 1)
        #expect(index.songCount(inFolder: "/") == 0)
    }
}

@Suite("Source folder relocation")
struct SourceFolderRelocationPolicyTests {
    @Test("Only whole folder components are relocated")
    func relocatedPaths() {
        let old = "/音乐/华语"
        let new = "/音乐/华语流行"
        #expect(SourceFolderRelocationPolicy.relocatedPath("/音乐/华语", from: old, to: new) == "/音乐/华语流行")
        #expect(SourceFolderRelocationPolicy.relocatedPath("/音乐/华语/", from: old, to: new) == "/音乐/华语流行")
        #expect(SourceFolderRelocationPolicy.relocatedPath("/音乐/华语/陈试声/纸船.flac", from: old, to: new)
            == "/音乐/华语流行/陈试声/纸船.flac")
        #expect(SourceFolderRelocationPolicy.relocatedPath("/音乐/华语经典/a.flac", from: old, to: new) == nil)
        #expect(SourceFolderRelocationPolicy.relocatedPath("/音乐/a.flac", from: old, to: new) == nil)
        #expect(SourceFolderRelocationPolicy.relocatedPath("Music/Jazz/a.flac", from: "Music/Jazz/", to: "Music/Swing")
            == "Music/Swing/a.flac")
    }

    @Test("Folder names are trimmed and must stay in the same folder")
    func folderNames() {
        #expect(SourceFolderRelocationPolicy.validatedFolderName("  陈试声 ") == "陈试声")
        #expect(SourceFolderRelocationPolicy.validatedFolderName("") == nil)
        #expect(SourceFolderRelocationPolicy.validatedFolderName("..") == nil)
        #expect(SourceFolderRelocationPolicy.validatedFolderName("a/b") == nil)
        #expect(SourceFolderRelocationPolicy.validatedFolderName(String(repeating: "a", count: 256)) == nil)
        #expect(SourceFolderRelocationPolicy.siblingPath(of: "/音乐/华语/", named: "流行") == "/音乐/流行")
        #expect(SourceFolderRelocationPolicy.siblingPath(of: "Music/Jazz", named: "Swing") == "Music/Swing")
        #expect(SourceFolderRelocationPolicy.siblingPath(of: "Jazz", named: "Swing") == "Swing")
    }

    @Test("A folder that is or contains a scan root cannot be renamed in place")
    func scanRoots() {
        #expect(SourceFolderRelocationPolicy.touchesScanRoots("/音乐", selections: ["/音乐/华语"], sourceType: .smb))
        #expect(SourceFolderRelocationPolicy.touchesScanRoots("/音乐/华语", selections: ["/音乐/华语"], sourceType: .smb))
        #expect(!SourceFolderRelocationPolicy.touchesScanRoots("/音乐/华语/陈试声", selections: ["/音乐/华语"], sourceType: .smb))
    }

    @Test("The scan index follows the renamed folder and keeps song IDs")
    func indexRelocation() {
        func item(_ path: String, parent: String?, directory: Bool, songs: [String] = []) -> SourceSyncIndexedItem {
            SourceSyncIndexedItem(
                stableKey: "path:\(path.lowercased())", path: path,
                displayName: (path as NSString).lastPathComponent, parentPath: parent,
                isDirectory: directory, songIDs: songs, size: 1, modifiedDate: nil, revision: nil,
                sidecarFingerprint: directory ? nil : "fp"
            )
        }
        var state = SourceSyncState(sourceID: "s", scopeFingerprint: "f")
        let entries = [
            item("/音乐/华语", parent: "/音乐", directory: true),
            item("/音乐/华语/纸船.flac", parent: "/音乐/华语", directory: false, songs: ["song-1"]),
            item("/音乐/华语经典/某首歌.flac", parent: "/音乐/华语经典", directory: false, songs: ["song-2"]),
        ]
        for entry in entries { state.index[entry.stableKey] = entry }
        state.missingStableKeys["path:/音乐/华语/纸船.flac"] = 1
        state.pendingDirectories = ["/音乐/华语"]

        let moved = SourceFolderRelocationPolicy.relocate(&state, from: "/音乐/华语", to: "/音乐/流行")

        #expect(moved == 2)
        #expect(state.index["path:/音乐/华语/纸船.flac"] == nil)
        let song = state.index["path:/音乐/流行/纸船.flac"]
        #expect(song?.songIDs == ["song-1"])
        #expect(song?.parentPath == "/音乐/流行")
        #expect(song?.sidecarFingerprint == nil)
        #expect(state.index["path:/音乐/流行"]?.displayName == "流行")
        #expect(state.index["path:/音乐/华语经典/某首歌.flac"]?.songIDs == ["song-2"])
        #expect(state.identityAliases["path:/音乐/华语/纸船.flac"] == "path:/音乐/流行/纸船.flac")
        #expect(state.missingStableKeys.isEmpty)
        #expect(state.pendingDirectories == ["/音乐/流行"])
    }

    @Test("Unindexed audio files in a browsed folder build a complete continuous playback queue")
    func playableFolderQueueIncludesUnindexedFilesInOrder() {
        func entry(_ name: String, size: Int64) -> SourceFileBrowserPolicy.Entry {
            .init(name: name, path: "/音乐/\(name)", isDirectory: false, size: size, modifiedDate: nil)
        }
        let listing = SourceFileBrowserPolicy.listing(of: [
            entry("01 Intro.flac", size: 12_000),
            entry("02 Second.mp3", size: 8_000),
            entry("03 Finale.wav", size: 24_000),
        ])
        let indexedSecond = Song(
            id: "lib-song-2",
            title: "Indexed Second",
            duration: 180,
            fileFormat: .mp3,
            filePath: "/音乐/02 Second.mp3",
            sourceID: "local-src",
            fileSize: 8_000
        )
        let queue = SourceFileBrowserPolicy.playableFolderQueue(
            for: listing.audioFiles,
            sourceID: "local-src",
            indexedSongs: { path in path == "/音乐/02 Second.mp3" ? [indexedSecond] : [] }
        )
        #expect(queue.count == 3)
        #expect(queue[0].title == "01 Intro")
        #expect(queue[0].filePath == "/音乐/01 Intro.flac")
        #expect(queue[0].fileFormat == .flac)
        #expect(queue[1].id == "lib-song-2")
        #expect(queue[2].title == "03 Finale")
        #expect(queue[2].filePath == "/音乐/03 Finale.wav")
        #expect(queue[2].fileFormat == .wav)
    }
}

@Suite("Source file move")
struct SourceFileMovePlanTests {
    private func file(_ name: String, in folder: String = "/音乐/华语") -> SourceFileBrowserPolicy.Entry {
        .init(name: name, path: folder + "/" + name, isDirectory: false, size: 1, modifiedDate: nil)
    }

    @Test("Same-name lyrics and covers move with the song")
    func sidecarsFollow() throws {
        let moves = try SourceFileMovePlan.moves(
            audioPath: "/音乐/华语/纸船.flac",
            sourceEntries: [file("纸船.flac"), file("纸船.lrc"), file("纸船-cover.jpg"),
                            file("某首歌.flac"), file("cover.jpg"), file("纸船.txt")],
            destinationDirectory: "/音乐/陈试声",
            destinationNames: ["某首歌.flac"]
        )
        #expect(moves == [
            .init(from: "/音乐/华语/纸船.flac", to: "/音乐/陈试声/纸船.flac"),
            .init(from: "/音乐/华语/纸船.lrc", to: "/音乐/陈试声/纸船.lrc"),
            .init(from: "/音乐/华语/纸船-cover.jpg", to: "/音乐/陈试声/纸船-cover.jpg"),
        ])
    }

    @Test("A name already in the destination stops the whole move")
    func collision() {
        #expect(throws: SourceFileMovePlan.Failure.collision("纸船.lrc")) {
            try SourceFileMovePlan.moves(
                audioPath: "/音乐/华语/纸船.flac",
                sourceEntries: [file("纸船.flac"), file("纸船.lrc")],
                destinationDirectory: "/音乐/陈试声/",
                destinationNames: ["纸船.LRC"]
            )
        }
        #expect(throws: SourceFileMovePlan.Failure.cue) {
            try SourceFileMovePlan.moves(
                audioPath: "/音乐/华语/纸船.flac",
                sourceEntries: [file("纸船.flac"), file("album.cue")],
                destinationDirectory: "/音乐", destinationNames: []
            )
        }
    }

    @Test("Root moves use the path returned by file listings on rescan")
    func canonicalRoot() throws {
        for destination in ["/", ""] {
            let steps = try SourceFileMovePlan.moves(
                audioPath: "/album/Clip.mp3", sourceEntries: [file("Clip.mp3", in: "/album")],
                destinationDirectory: destination, destinationNames: []
            )
            #expect(steps.map(\.to) == ["/Clip.mp3"])
        }
    }

    @Test("An unindexed same-stem sibling keeps shared sidecars")
    func sharedCompanions() throws {
        let entries = ["Clip.mp3", "CLIP.flac", "clip.lrc", "Clip-cover.jpg", "Clip-back.png",
                       "Clip.mp4", "Clip-cover.lrc"].map { file($0, in: "/album") }
        let steps = try SourceFileMovePlan.moves(
            audioPath: "/album/Clip.mp3", sourceEntries: entries, destinationDirectory: "/", destinationNames: []
        )
        #expect(steps.filter(\.keepsOriginal).map(\.to) == ["/clip.lrc", "/Clip-cover.jpg", "/Clip-back.png", "/Clip.mp4"])
        #expect(steps.filter { !$0.keepsOriginal }.map(\.to) == ["/Clip.mp3"])
        #expect(throws: SourceFileMovePlan.Failure.collision("clip.lrc")) {
            try SourceFileMovePlan.moves(audioPath: "/album/Clip.mp3", sourceEntries: entries,
                                         destinationDirectory: "/", destinationNames: ["Clip.LRC"])
        }
    }

    @Test("Legacy root moves retain identity at connector roots and respect existing rows")
    func legacyRootMoves() throws {
        var old = Song(id: "preserved", title: "Clip", fileFormat: .flac, filePath: "Clip.flac", sourceID: "source")
        old.lyricsFileName = "Clip.lrc"
        old.coverArtFileName = "artwork-cache.jpg"
        for root in ["/", "/home/music"] {
            let expected = try #require(RemotePathScopePolicy(rootPath: root).resolvedPath(forStoredPath: "Clip.flac"))
            let steps = try SourceFileMovePlan.moves(
                audioPath: "/other/Clip.flac", sourceEntries: [file("Clip.flac", in: "/other")],
                destinationDirectory: root, destinationNames: []
            )
            #expect(steps.first?.to == expected)
            let repaired = try #require(SourceFileMovePlan.repairingLegacyRootMoves(in: [old], root: root).first)
            #expect(repaired.id == old.id && repaired.filePath == expected)
            #expect(repaired.lyricsFileName == (root as NSString).appendingPathComponent("Clip.lrc"))
            #expect(repaired.coverArtFileName == old.coverArtFileName)
            var current = repaired
            current.id = "already-at-root"
            #expect(SourceFileMovePlan.repairingLegacyRootMoves(in: [old, current], root: root) == [old, current])
        }
        #expect(SourceFileMovePlan.repairingLegacyRootMoves(in: [old], root: nil) == [old])
    }

    @Test("Only CUE sheets referencing the selected audio block moving it")
    func cueReferences() throws {
        let entries = ["Clip.mp3", "Disc.cue"].map { file($0, in: "/album") }
        func plan(fileName: String, type: MusicSourceType) throws -> [SourceFileMovePlan.Move] {
            let sheet = Data("FILE \"\(fileName)\" WAVE\n".utf8)
            let names = try #require(CueSheetParser.referencedFileNames(data: sheet))
            return try SourceFileMovePlan.moves(
                audioPath: "/album/Clip.mp3", sourceEntries: entries,
                destinationDirectory: "/", destinationNames: [],
                cueReferences: ["/album/Disc.cue": names], sourceType: type
            )
        }
        #expect(try plan(fileName: "Other.wav", type: .webdav).count == 1)
        #expect(try plan(fileName: "other/Clip.mp3", type: .local).count == 1)
        #expect(throws: SourceFileMovePlan.Failure.cue) { try plan(fileName: "./CLIP.MP3", type: .local) }
        #expect(throws: SourceFileMovePlan.Failure.cue) { try plan(fileName: "disc\\clip.mp3", type: .sftp) }
    }

    /// é 写成一个字符还是两个，在很多服务器上是两个文件，`String` 的 `==` 却分不出来：下面都按字节比。
    private func bytes(_ path: String) -> [UInt8] { Array(path.utf8) }

    @Test("Names that differ only in Unicode form are two files, in either listing order",
          arguments: [false, true], [false, true])
    func unicodeTwins(asksForComposed: Bool, listsComposedFirst: Bool) throws {
        let composed = file("Caf\u{E9}.flac"), decomposed = file("Cafe\u{301}.flac")
        let (asked, other) = asksForComposed ? (composed, decomposed) : (decomposed, composed)
        let songs = listsComposedFirst ? [composed, decomposed] : [decomposed, composed]
        for shared in ["Caf\u{E9}.lrc", "Cafe\u{301}-cover.jpg"].map({ file($0) }) {
            func plan(_ entries: [SourceFileBrowserPolicy.Entry], taken: [String] = []) throws -> [SourceFileMovePlan.Move] {
                try SourceFileMovePlan.moves(audioPath: asked.path, sourceEntries: entries,
                                             destinationDirectory: "/音乐/陈试声", destinationNames: taken)
            }
            let steps = try plan(songs + [shared])
            #expect(steps.map { bytes($0.from) } == [asked, shared].map { bytes($0.path) })
            #expect(steps.map { bytes($0.to) } == [asked, shared].map { bytes("/音乐/陈试声/" + $0.name) })
            #expect(steps.map(\.keepsOriginal) == [false, true], "the other song still uses it")

            // 要的那个不在列表里，不能拿另一个顶上；列表是旧的、它其实还在，也一样先不动。
            #expect(throws: SourceFileMovePlan.Failure.missingFile) { try plan([other, shared]) }
            #expect(try plan([asked, shared]).map(\.keepsOriginal) == [false, false])
            // 目标里有另一种写法的同名文件：照旧算撞名。
            #expect(throws: SourceFileMovePlan.Failure.collision(asked.name)) { try plan(songs, taken: [other.name]) }
        }
        // `.stem.mp4` 的扩展名像 MV，但它是另一首歌，不当成这一首的附件。
        let stems = songs.map { file($0.name.replacingOccurrences(of: ".flac", with: ".stem.mp4")) }
        let wanted = asked.path.replacingOccurrences(of: ".flac", with: ".stem.mp4")
        let steps = try SourceFileMovePlan.moves(audioPath: wanted, sourceEntries: stems, destinationDirectory: "/", destinationNames: [])
        #expect(steps.map { bytes($0.from) } == [bytes(wanted)])
    }

    @Test("Two CUE sheets whose names differ only in Unicode form can't vouch for each other")
    func unicodeTwinSheets() throws {
        let sheets = [file("Caf\u{E9}.cue"), file("Cafe\u{301}.cue")]
        for (listed, references) in [(sheets, ["纸船.flac", "别的.flac"]), (sheets.reversed(), ["纸船.flac", "别的.flac"])] {
            // 按路径记的字典里两张挤成一条，后读的盖掉先读的。
            var cueReferences: [String: [String]] = [:]
            for (sheet, reference) in zip(listed, references) { cueReferences[sheet.path] = [reference] }
            #expect(throws: SourceFileMovePlan.Failure.cue) {
                try SourceFileMovePlan.moves(
                    audioPath: "/音乐/华语/纸船.flac", sourceEntries: [file("纸船.flac")] + listed,
                    destinationDirectory: "/", destinationNames: [], cueReferences: cueReferences, sourceType: .smb
                )
            }
        }
        // 只有一张时照旧：提到这首歌的哪种写法都不动。
        for reference in ["Caf\u{E9}.flac", "Cafe\u{301}.flac"] {
            #expect(throws: SourceFileMovePlan.Failure.cue) {
                try SourceFileMovePlan.moves(
                    audioPath: "/音乐/华语/Caf\u{E9}.flac", sourceEntries: [file("Caf\u{E9}.flac"), sheets[0]],
                    destinationDirectory: "/", destinationNames: [],
                    cueReferences: [sheets[0].path: [reference]], sourceType: .smb
                )
            }
        }
    }

    @Test("Folders can't move into themselves or back where they are")
    func folderTargets() {
        #expect(SourceFileMovePlan.canMoveFolder("/音乐/华语", into: "/音乐/流行"))
        #expect(SourceFileMovePlan.canMoveFolder("/音乐/华语", into: "/"))
        #expect(!SourceFileMovePlan.canMoveFolder("/音乐/华语", into: "/音乐"))
        #expect(!SourceFileMovePlan.canMoveFolder("/音乐/华语", into: "/音乐/华语/陈试声"))
        #expect(!SourceFileMovePlan.canMoveFolder("/音乐/华语", into: "/音乐/华语"))
    }
}

