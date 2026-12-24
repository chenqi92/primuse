import Foundation
import Testing
@testable import PrimuseKit

@Suite("Scan directory skips")
struct ScanDirectorySkipPolicyTests {
    @Test("A link that points back up repeats the same folders at the end of the path")
    func detectsRepeatedSuffix() {
        #expect(ScanDirectoryLoopPolicy.looksLikeLoop("/共享文件/音乐/华语/link/link/link"))
        #expect(ScanDirectoryLoopPolicy.looksLikeLoop("/share/音乐/专辑/备份/专辑/备份/专辑/备份"))
        #expect(ScanDirectoryLoopPolicy.looksLikeLoop("/a/" + Array(repeating: "x", count: 41).joined(separator: "/")))
    }

    @Test("Ordinary library layouts are never treated as loops")
    func ordinaryPathsPass() {
        #expect(!ScanDirectoryLoopPolicy.looksLikeLoop("/共享文件/音乐/某位歌手/某张专辑/CD1"))
        #expect(!ScanDirectoryLoopPolicy.looksLikeLoop("/Music/Disc 1/Disc 1"))
        #expect(!ScanDirectoryLoopPolicy.looksLikeLoop("/Music/Album/Album"))
        #expect(!ScanDirectoryLoopPolicy.looksLikeLoop("/"))
        #expect(!ScanDirectoryLoopPolicy.looksLikeLoop("/a/b/a/b"))
    }

    @Test("Only unreadable folders below a selected root are skipped")
    func unreadableDirectoryPolicy() {
        #expect(ScanUnreadableDirectoryPolicy.skips(isUnreadable: true, isSelectedRoot: false))
        #expect(!ScanUnreadableDirectoryPolicy.skips(isUnreadable: true, isSelectedRoot: true))
        #expect(!ScanUnreadableDirectoryPolicy.skips(isUnreadable: false, isSelectedRoot: false))
    }

    @Test("NAS and Windows system folders are not walked, whatever their case")
    func systemFolders() {
        for name in [
            "@eaDir", "#recycle", "#RECYCLE", "$RECYCLE.BIN", "System Volume Information", "lost+found", "#snapshot",
            ".Trash", ".Trashes", ".AppleDouble", ".@__thumb", ".Spotlight-V100", ".fseventsd",
            ".TemporaryItems", ".dropbox.cache", ".SynologyWorkingDirectory",
        ] {
            #expect(ScanSystemFolderPolicy.skips(folderName: name))
        }
        for name in ["Music", "recycle", "eaDir", "Lost", "System", "#recycle collection", ".hack", "...And Justice for All"] {
            #expect(!ScanSystemFolderPolicy.skips(folderName: name))
        }
    }

    @Test("macOS AppleDouble resource fork files are skipped without affecting normal dot-prefixed tracks")
    func skipsAppleDoubleFilesOnly() {
        for name in ["._01 Track.flac", "._Album.cue", "._cover.jpg", "._bonus.mp4"] {
            #expect(ScanSystemFolderPolicy.skipsFile(fileName: name))
        }
        for name in ["01 Track.flac", "...And Justice for All.flac", ".hack OST.m4a", "_intro.mp3"] {
            #expect(!ScanSystemFolderPolicy.skipsFile(fileName: name))
        }
        struct Entry: SidecarDirectoryItem {
            let sidecarName: String
            let sidecarPath: String
            let sidecarIsDirectory = false
            let sidecarSize: Int64 = 4096
            let sidecarModifiedDate: Date? = nil
            let sidecarRevision: String? = nil
            let sidecarProviderID: String? = nil
        }
        let index = SidecarDirectoryIndex([
            Entry(sidecarName: "._01.flac", sidecarPath: "/Music/._01.flac"),
            Entry(sidecarName: "._01.lrc", sidecarPath: "/Music/._01.lrc"),
            Entry(sidecarName: "._cover.jpg", sidecarPath: "/Music/._cover.jpg"),
            Entry(sidecarName: "01.flac", sidecarPath: "/Music/01.flac"),
        ])
        #expect(index.sameNameLyrics(basename: "._01") == nil)
        #expect(index.folderCover() == nil)
        #expect(!index.containsAudioOrStream(basename: "._01"))
    }

    @Test("Songs indexed inside a system folder are found by that folder's own path")
    func enclosingSystemFolders() {
        #expect(ScanSystemFolderPolicy.enclosingSystemFolders(ofPath: "/Music/#recycle/Old/a.flac") == ["/Music/#recycle"])
        #expect(ScanSystemFolderPolicy.enclosingSystemFolders(ofPath: "/Music/.Trash/Old/a.flac") == ["/Music/.Trash"])
        #expect(ScanSystemFolderPolicy.enclosingSystemFolders(ofPath: "/Share/#recycle/@eaDir/b.mp3")
            == ["/Share/#recycle", "/Share/#recycle/@eaDir"])
        #expect(ScanSystemFolderPolicy.enclosingSystemFolders(ofPath: "/Music/Album/lost+found").isEmpty)
        #expect(ScanSystemFolderPolicy.enclosingSystemFolders(ofPath: "/Music/Album/a.flac").isEmpty)

        let kept = Song(id: "kept", title: "a", fileFormat: .flac, filePath: "/Music/#recycle/a.flac", sourceID: "s")
        let other = Song(id: "other", title: "b", fileFormat: .flac, filePath: "/Music/Album/b.flac", sourceID: "s")
        let grouped = ScanSystemFolderPolicy.songsBySystemFolder([kept, other]) {
            ScanSystemFolderPolicy.enclosingSystemFolders(ofPath: $0)
        }
        #expect(grouped.keys.sorted() == ["/Music/#recycle"])
        #expect(grouped["/Music/#recycle"]?.map(\.id) == ["kept"])
    }

    @Test("A folder lost to one network failure is listed once more in the same walk")
    func postponesOncePerWalk() {
        var ledger = ScanDirectoryRetryLedger()
        ledger.noteListed()
        let first = ledger.postpones("/Music/B", isNetworkFailure: true)
        #expect(first)
        let again = ledger.postpones("/Music/B", isNetworkFailure: true)
        #expect(!again)
        let otherReason = ledger.postpones("/Music/C", isNetworkFailure: false)
        #expect(!otherReason)
        let otherFolder = ledger.postpones("/Music/C", isNetworkFailure: true)
        #expect(otherFolder)
    }

    @Test("A source that never answered, or stopped answering, is not asked again for every folder")
    func doesNotHammerAnUnreachableSource() {
        var unreachable = ScanDirectoryRetryLedger()
        let neverListed = unreachable.postpones("/Music", isNetworkFailure: true)
        #expect(!neverListed)

        var dropped = ScanDirectoryRetryLedger()
        dropped.noteListed()
        let postponed = (0..<100).filter { dropped.postpones("/Music/\($0)", isNetworkFailure: true) }
        #expect(postponed.count == ScanDirectoryRetryLedger.maximumConsecutivePostponements)
        dropped.noteListed()
        let afterRecovery = dropped.postpones("/Music/late", isNetworkFailure: true)
        #expect(afterRecovery)
    }
}
