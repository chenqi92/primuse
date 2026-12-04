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
}
