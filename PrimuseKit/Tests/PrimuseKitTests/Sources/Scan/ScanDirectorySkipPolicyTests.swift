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

    // MARK: Folders that could not be listed for the moment

    private struct SimulatedWalk {
        var asked: [String] = []
        var listed: [String] = []
        /// 补列几次还是不行、不再等的文件夹。
        var failed: [String] = []
        var pauses: [TimeInterval] = []
        /// 源一直不应答，剩下的留给续扫。
        var stoppedWith: [String]?
    }

    /// 照走查用这份账的办法走一遍，不真的等：没列出来的排到最后，同时列几个由账说了算。`timeouts` 是每个文件夹头几次列不出来。
    private func walk(
        _ folders: [String], timeouts: [String: Int], ledger: ScanDirectoryRetryLedger
    ) -> SimulatedWalk {
        var result = SimulatedWalk()
        var ledger = ledger
        var pending = folders
        var left = timeouts
        while !pending.isEmpty {
            let batch = pending.filter { ledger.admits($0) }.prefix(ledger.listingsAtOnce)
            if batch.isEmpty {
                guard let pause = ledger.nextRound() else {
                    result.stoppedWith = pending
                    return result
                }
                result.pauses.append(pause)
                continue
            }
            for folder in batch {
                result.asked.append(folder)
                pending.removeAll { $0 == folder }
                if let remaining = left[folder], remaining > 0 {
                    left[folder] = remaining - 1
                    if ledger.postpones(folder, isTemporary: true) {
                        pending.append(folder)
                    } else {
                        result.failed.append(folder)
                    }
                } else {
                    ledger.noteListed()
                    result.listed.append(folder)
                }
            }
        }
        return result
    }

    @Test("A folder that times out once, or three times, is listed again later in the same walk")
    func listsAFolderAgainAfterTheOthers() {
        let folders = ["/A", "/B", "/C"]
        let once = walk(folders, timeouts: ["/A": 1], ledger: .init())
        #expect(once.asked == ["/A", "/B", "/C", "/A"], "the others are listed first")
        #expect(once.listed == ["/B", "/C", "/A"])
        #expect(once.pauses == [2])
        #expect(once.failed.isEmpty && once.stoppedWith == nil)

        let threeTimes = walk(folders, timeouts: ["/A": 3], ledger: .init())
        #expect(threeTimes.listed == ["/B", "/C", "/A"])
        #expect(threeTimes.pauses == [2, 6, 15], "each round waits longer")
        #expect(threeTimes.stoppedWith == nil)
    }

    @Test("A folder that always times out is given up after a few tries, the rest of the walk is done")
    func givesUpOnOneFolder() {
        let result = walk(["/A", "/B", "/C"], timeouts: ["/A": .max], ledger: .init())
        #expect(result.listed == ["/B", "/C"])
        #expect(result.failed == ["/A"])
        #expect(result.asked.filter { $0 == "/A" }.count == 4)
        #expect(result.stoppedWith == nil)
    }

    @Test("Errors that will not go away by themselves are not tried again")
    func otherErrorsFailAtOnce() {
        var ledger = ScanDirectoryRetryLedger()
        let postponed = ledger.postpones("/A", isTemporary: false)
        #expect(!postponed)
        #expect(ledger.admits("/A") && !ledger.isHolding)
    }

    @Test("A source that stops answering is not asked for every folder that is left")
    func doesNotHammerASilentSource() {
        let folders = (0..<500).map { "/Music/\($0)" }
        let silent = Dictionary(uniqueKeysWithValues: folders.map { ($0, Int.max) })
        let fromTheStart = walk(folders, timeouts: silent, ledger: .init())
        #expect(fromTheStart.asked.count == 2 + 3, "two folders, then one in each of three more rounds")
        #expect(fromTheStart.pauses == [2, 6, 15])
        #expect(fromTheStart.stoppedWith?.count == 500, "every folder is left for the next run")

        var halfway = silent
        for folder in folders.prefix(100) { halfway[folder] = nil }
        let dropped = walk(folders, timeouts: halfway, ledger: .init(listingsAtOnce: 4))
        #expect(dropped.listed.count == 100)
        #expect(dropped.asked.count == 100 + 4 + 3, "the four in flight, then one in each of three more rounds")
        #expect(dropped.stoppedWith?.count == 400)
        #expect(dropped.failed.isEmpty)
    }

    @Test("The walk goes on as soon as the source answers again")
    func recovers() {
        let folders = (0..<50).map { "/Music/\($0)" }
        let flaky = Dictionary(uniqueKeysWithValues: folders.prefix(4).map { ($0, 1) })
        let result = walk(folders, timeouts: flaky, ledger: .init(listingsAtOnce: 4))
        #expect(Set(result.listed) == Set(folders))
        #expect(result.pauses == [2])
    }

    @Test("After one folder gets no answer the walk lists one at a time, and widens again as answers keep coming")
    func listsFewerAtOnceWhileTheSourceIsSlow() {
        var ledger = ScanDirectoryRetryLedger(listingsAtOnce: 4)
        #expect(ledger.listingsAtOnce == 4)
        let postponed = ledger.postpones("/Big", isTemporary: true)
        #expect(postponed)
        #expect(ledger.listingsAtOnce == 1, "several large folders on one slow line can keep all of them from finishing")
        var widths: [Int] = []
        for _ in 0..<16 {
            ledger.noteListed()
            widths.append(ledger.listingsAtOnce)
        }
        #expect(widths == [1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 4])
        let refused = ledger.postpones("/Locked", isTemporary: false)
        #expect(!refused)
        #expect(ledger.listingsAtOnce == 4, "a folder the server refuses says nothing about the line")
    }

    @Test("Where nothing resumes the scan later, a walk that had begun waits longer before it stops")
    func longerPausesOnlyAfterProgress() {
        let folders = (0..<20).map { "/Music/\($0)" }
        let silent = Dictionary(uniqueKeysWithValues: folders.map { ($0, Int.max) })
        let ledger = ScanDirectoryRetryLedger(longerPauses: [60, 120])
        #expect(walk(folders, timeouts: silent, ledger: ledger).pauses == [2, 6, 15])
        var halfway = silent
        halfway["/Music/0"] = nil
        #expect(walk(folders, timeouts: halfway, ledger: ledger).pauses == [2, 6, 15, 60, 120])
    }

    // MARK: Which errors pass by themselves

    private func serverAnswers(_ status: Int) -> [any Error] {
        [
            HTTPResponseFailure(statusCode: status), AudiobookshelfServiceError.badServerResponse(status),
            SongloftServiceError.badServerResponse(status), TingReaderServiceError.badServerResponse(status),
            DaoLiYuServiceError.badServerResponse(status), FnMusicServiceError.badServerResponse(status),
            SynologyAudioStationError.badServerResponse(status), OpenListServiceError.badHTTPStatus(status),
        ]
    }

    @Test("A proxy that got no answer from the server is the same as no answer", arguments: [408, 502, 503, 504, 522, 524])
    func gatewayAnswersPass(status: Int) {
        for error in serverAnswers(status) {
            #expect(ScanTemporaryFailurePolicy.isTemporary(error), "\(error)")
            #expect(ScanTemporaryFailurePolicy.unansweredStatus(of: error) == status)
        }
        #expect(ScanTemporaryFailurePolicy.isTimeout(statusCode: status) == [408, 504, 524].contains(status))
    }

    @Test("What the server itself answered stays an answer", arguments: [400, 401, 403, 404, 429, 500, 501])
    func realAnswersDoNotPass(status: Int) {
        for error in serverAnswers(status) {
            #expect(!ScanTemporaryFailurePolicy.isTemporary(error), "\(error)")
        }
    }

    @Test("A server that names how long to wait is waited for, not asked again after a few seconds")
    func retryAfterIsARateLimit() {
        #expect(!ScanTemporaryFailurePolicy.isTemporary(HTTPResponseFailure(statusCode: 503, retryAfter: 120)))
        #expect(!ScanTemporaryFailurePolicy.isTemporary(HTTPResponseFailure(statusCode: 504, isRateLimited: true)))
        #expect(ScanTemporaryFailurePolicy.isTemporary(URLError(.timedOut)))
        #expect(!ScanTemporaryFailurePolicy.isTemporary(CancellationError()))
    }

    // MARK: Single requests

    @Test("A page the proxy answered with 504 is asked for again")
    func asksAgainAfterAGatewayTimeout() async throws {
        var asked = 0
        let page = try await ScanRequestRetryPolicy.asking(pauses: [0.001]) {
            asked += 1
            if asked == 1 { throw AudiobookshelfServiceError.badServerResponse(504) }
            return "page"
        }
        #expect(page == "page")
        #expect(asked == 2)
    }

    @Test("A request that times out is sent again a few times, waiting longer each time", arguments: [0, 1, 3, 4, Int.max])
    func asksAgainAFewTimes(timeouts: Int) async throws {
        let pauses: [TimeInterval] = [0.001, 0.002, 0.003]
        var asked = 0
        var waits: [TimeInterval] = []
        var answer: String?
        do {
            answer = try await ScanRequestRetryPolicy.asking(
                pauses: pauses, willAskAgain: { _, wait, _ in waits.append(wait) }
            ) {
                asked += 1
                if asked <= timeouts { throw URLError(.timedOut) }
                return "page"
            }
        } catch {
            #expect((error as? URLError)?.code == .timedOut, "the last error is handed on")
        }
        #expect((answer == "page") == (timeouts <= 3))
        #expect(asked == min(timeouts, 3) + 1)
        #expect(waits == Array(pauses.prefix(timeouts)))
    }

    @Test("Only errors that may pass are tried again, and a cancelled scan does not wait")
    func stopsAskingAtOnce() async throws {
        var asked = 0
        await #expect(throws: URLError.self) {
            try await ScanRequestRetryPolicy.asking(pauses: [0.001]) {
                asked += 1
                throw URLError(.userAuthenticationRequired)
            }
        }
        #expect(asked == 1)

        let waiting = Task {
            try await ScanRequestRetryPolicy.asking(pauses: [600]) { () async throws -> Void in throw URLError(.timedOut) }
        }
        try await Task.sleep(for: .milliseconds(20))
        waiting.cancel()
        let outcome = await waiting.result
        #expect(throws: (any Error).self) { try outcome.get() }
    }

    @Test("A walk that restarts from the first page only waits once it has read something")
    func firstPageIsNotAskedAgain() {
        #expect(ScanRequestRetryPolicy.pausesWithinWalk(hasReadSome: false).isEmpty)
        #expect(ScanRequestRetryPolicy.pausesWithinWalk(hasReadSome: true) == ScanRequestRetryPolicy.pauses)
        #expect(ScanRequestRetryPolicy.pauses == ScanRequestRetryPolicy.pauses.sorted())
        #expect(ScanRequestRetryPolicy.pause(afterFailures: 0) == nil)
        #expect(ScanRequestRetryPolicy.pause(afterFailures: 4) == nil)
    }
}
