import Foundation
import PrimuseKit
import XCTest
import SFTPKit
@testable import Primuse

/// 扫描的累积表改成与已有的歌共用一份数组(`ScanSongAccumulator`)之后,终态快照必须与原来逐项一样。
/// 文件走查的提交又改成只用「这一轮遇到的歌的 id + 改过的行」(不带整份快照):这里每跑一轮都核对,
/// 开始时的歌盖上走查交出来的改动行、走完时去掉没遇到的,和终态快照逐项相同;不带快照再跑一遍,
/// 遇到的 id、走没走完、改动的行也都一样。守住会让歌被误删或重复的几种情形:没变的照原样、删掉的文件去掉、
/// 改过的文件原地替换、新文件排在最后、有目录列不出来时一首都不删。改名的情形见 `SongFileRenameTests`,
/// 本机排除、墓碑、CUE 分轨的保留见 `DirectoryScanCooldownTests` 里的整轮扫描用例。
final class ConnectorScannerPruneTests: XCTestCase {
    private actor Tree {
        private var listings: [String: [RemoteFileItem]]
        private var failing: Set<String> = []
        private var missing: Set<String> = []
        private var denied: Set<String> = []
        private var signedOut: Set<String> = []
        private var timeouts: [String: Int] = [:]
        private var readTimeouts = 0
        private var contents: [String: Data] = [:]
        private var readErrors: [String: any Error] = [:]
        private var readLimits: [String: [Int]] = [:]
        private var pastEndError: (any Error)?
        private var quotaExhausted = false
        private(set) var readAttempts = 0
        private(set) var listed: [String] = []

        init(_ listings: [String: [RemoteFileItem]]) { self.listings = listings }

        func list(_ path: String) throws -> [RemoteFileItem] {
            listed.append(path)
            if failing.contains(path) { throw HTTPResponseFailure(statusCode: 500) }
            if missing.contains(path) { throw SourceError.pathNotFound(path) }
            if denied.contains(path) { throw RemoteLocationUnreadableError.accessDenied(path) }
            if signedOut.contains(path) { throw SourceError.authenticationFailed }
            if let left = timeouts[path], left > 0 {
                timeouts[path] = left - 1
                throw URLError(.timedOut)
            }
            return listings[path] ?? []
        }

        func read(_ path: String, length: Int64) throws -> Data {
            readAttempts += 1
            if readTimeouts > 0 {
                readTimeouts -= 1
                throw URLError(.timedOut)
            }
            if quotaExhausted {
                throw CloudDriveError.downloadQuotaExceeded(service: "123 云盘", detail: "自用下载流量不足，请购买自用下载流量或套餐")
            }
            if let error = readErrors[path] { throw error }
            guard let data = contents[path] else { throw SourceError.fileNotFound(path) }
            if let pastEndError, length > data.count { throw pastEndError }
            var limit = Int(length)
            if var limits = readLimits[path], !limits.isEmpty {
                limit = limits.removeFirst()
                readLimits[path] = limits
            }
            return data.prefix(limit)
        }

        /// 读这个文件一直失败;给 nil 恢复正常。
        func failReads(of path: String, with error: (any Error)?) { readErrors[path] = error }
        /// 要的区间超出文件末尾时整个请求按这个错误失败(网盘的下载节点),不切到末尾为止。
        func refuseReadsPastTheEnd(with error: any Error) { pastEndError = error }
        /// 接下来几次读这个文件依次只回来这么多字节,之后照常。
        func cutReads(of path: String, to counts: [Int]) { readLimits[path] = counts }
        func set(_ path: String, _ items: [RemoteFileItem]) { listings[path] = items }
        func fail(_ path: String) { failing.insert(path) }
        func remove(_ path: String) { missing.insert(path) }
        func deny(_ path: String) { denied.insert(path) }
        func timeOut(_ paths: [String], times: Int) { for path in paths { timeouts[path] = times } }
        func timeOutReads(times: Int) { readTimeouts = times }
        func signOut(_ paths: [String]) { signedOut.formUnion(paths); listed.removeAll() }
        func write(_ path: String, _ data: Data) { contents[path] = data }
        func setQuotaExhausted(_ value: Bool) { quotaExhausted = value; readAttempts = 0 }
    }

    private struct TreeConnector: MusicSourceConnector {
        let tree: Tree
        let sourceID: String
        var mutationRoot: String?
        let directoryListingConcurrency = 1
        func connect() async throws {}
        func disconnect() async {}
        func listFiles(at path: String) async throws -> [RemoteFileItem] { try await tree.list(path) }
        func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data { try await tree.read(path, length: length) }
        func fileMutationRootPath() async throws -> String? { mutationRoot }
        func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
        func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
        func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    }

    private static func file(_ path: String, size: Int64 = 1_000, providerID: String? = nil) -> RemoteFileItem {
        RemoteFileItem(
            name: (path as NSString).lastPathComponent, path: path, isDirectory: false,
            size: size, modifiedDate: Date(timeIntervalSinceReferenceDate: 1_000), revision: "r\(size)",
            providerID: providerID
        )
    }

    private static func directory(_ path: String) -> RemoteFileItem {
        RemoteFileItem(name: (path as NSString).lastPathComponent, path: path, isDirectory: true, size: 0, modifiedDate: nil)
    }

    private func makeTree() -> Tree {
        Tree([
            "/": [Self.file("/a.flac"), Self.file("/b.flac"), Self.directory("/sub")],
            "/sub": [Self.file("/sub/c.flac"), Self.file("/sub/d.flac")],
        ])
    }

    /// 一轮走查交出来的东西。
    private struct Walk {
        var snapshot: [Song] = []
        var carriedSnapshot = false
        /// 走查记下的改动行,按先后(`takePendingChangedSongs`)。
        var changes: [Song] = []
        var outcome: ConnectorScanner.FileWalkOutcome?
        var encountered: Set<String> = []
        var terminalScannedCount = 0
        /// 走查停下时还没列到的文件夹。
        var pending: [String] = []
        var index = SourceSyncIndex()
        var failed = false
        /// 服务器不肯给内容的 .cue、光盘镜像数,源卡片据此说一句。
        var refusedSheets = 0
    }

    private func walk(
        _ tree: Tree, sourceID: String, sourceType: MusicSourceType? = nil, existing: [Song], identityIndex: SourceSyncIndex,
        mutationRoot: String?, carriesSnapshot: Bool
    ) async -> Walk {
        let scanner = ConnectorScanner(
            connector: TreeConnector(tree: tree, sourceID: sourceID, mutationRoot: mutationRoot), sourceID: sourceID, sourceType: sourceType,
            requestPauses: [0.01, 0.02, 0.03]
        )
        var result = Walk()
        do {
            for try await update in await scanner.scan(
                directories: ["/"], existingSongs: existing, identityIndex: identityIndex,
                fileWalkCarriesSnapshot: carriesSnapshot
            ) {
                result.changes.append(contentsOf: await scanner.takePendingChangedSongs())
                if update.carriesFullSnapshot {
                    result.snapshot = update.songs
                    result.carriedSnapshot = true
                } else {
                    XCTAssertTrue(update.songs.isEmpty)
                }
                if let outcome = update.fileWalkOutcome {
                    result.outcome = outcome
                    result.encountered = update.resumeState?.walkLog.songIDSet() ?? []
                    result.terminalScannedCount = update.scannedCount
                    result.pending = update.resumeState?.pendingDirectories ?? []
                }
            }
        } catch {
            result.failed = true
        }
        result.changes.append(contentsOf: await scanner.takePendingChangedSongs())
        result.index = await scanner.syncIndexSnapshot()
        result.refusedSheets = await scanner.refusedSheetCount
        return result
    }

    /// 新歌的加入时间是走查那一刻,两轮走查之间不同;别的字段都要一样。
    private static func rowsByID(_ songs: [Song], ignoringDateAdded: Bool = false) -> [String: Song] {
        var rows: [String: Song] = [:]
        for var song in songs {
            if ignoringDateAdded { song.dateAdded = .distantPast }
            rows[song.id] = song
        }
        return rows
    }

    /// 跑一轮扫描,返回终态快照与有没有报错。同时按文件走查的提交口径核对一遍(见类型说明)。
    private func scan(
        _ tree: Tree, sourceID: String, type: MusicSourceType? = nil, existing: [Song] = [], identityIndex: SourceSyncIndex = SourceSyncIndex(),
        mutationRoot: String? = nil, file: StaticString = #filePath, line: UInt = #line
    ) async -> (songs: [Song], failed: Bool, index: SourceSyncIndex, changes: [Song], refusedSheets: Int) {
        let full = await walk(
            tree, sourceID: sourceID, sourceType: type, existing: existing, identityIndex: identityIndex,
            mutationRoot: mutationRoot, carriesSnapshot: true
        )
        if let outcome = full.outcome {
            // 提交拿到的:开始时的歌(同一个 id 取第一份)盖上改动行(同一个 id 取最后一份),走完了才去掉没遇到的。
            var rebuilt: [String: Song] = [:]
            for song in existing where rebuilt[song.id] == nil { rebuilt[song.id] = song }
            for song in full.changes { rebuilt[song.id] = song }
            if outcome == .complete { rebuilt = rebuilt.filter { full.encountered.contains($0.key) } }
            XCTAssertEqual(rebuilt, Self.rowsByID(full.snapshot), "changes + encountered must rebuild the terminal snapshot",
                           file: file, line: line)
            XCTAssertEqual(outcome == .incomplete, full.failed, file: file, line: line)

            let bare = await walk(
                tree, sourceID: sourceID, sourceType: type, existing: existing, identityIndex: identityIndex,
                mutationRoot: mutationRoot, carriesSnapshot: false
            )
            XCTAssertFalse(bare.carriedSnapshot, "a file walk asked not to carry snapshots must not build one", file: file, line: line)
            XCTAssertEqual(bare.outcome, outcome, file: file, line: line)
            XCTAssertEqual(bare.failed, full.failed, file: file, line: line)
            XCTAssertEqual(bare.encountered, full.encountered, file: file, line: line)
            XCTAssertEqual(bare.terminalScannedCount, full.terminalScannedCount, file: file, line: line)
            XCTAssertEqual(
                Self.rowsByID(bare.changes, ignoringDateAdded: true), Self.rowsByID(full.changes, ignoringDateAdded: true),
                file: file, line: line
            )
            XCTAssertEqual(bare.changes.map(\.id), full.changes.map(\.id), file: file, line: line)
        }
        return (full.snapshot, full.failed, full.index, full.changes, full.refusedSheets)
    }

    func testUnchangedRescanKeepsEverySongInOrder() async throws {
        let tree = makeTree()
        let sourceID = "prune-\(UUID().uuidString)"
        let initial = await scan(tree, sourceID: sourceID)
        XCTAssertFalse(initial.failed)
        XCTAssertEqual(Set(initial.songs.map(\.filePath)), ["/a.flac", "/b.flac", "/sub/c.flac", "/sub/d.flac"])
        XCTAssertEqual(initial.changes.count, 4, "every new row is handed over as a change")
        let rescan = await scan(tree, sourceID: sourceID, existing: initial.songs)
        XCTAssertFalse(rescan.failed)
        XCTAssertEqual(rescan.songs.map(\.id), initial.songs.map(\.id))
        XCTAssertEqual(rescan.songs.map(\.fileSize), initial.songs.map(\.fileSize))
        XCTAssertTrue(rescan.changes.isEmpty, "an unchanged walk hands over no rows")
    }

    func testRemovedFileIsDroppedAndTheRestKeepTheirOrder() async throws {
        let tree = makeTree()
        let sourceID = "prune-\(UUID().uuidString)"
        let initial = await scan(tree, sourceID: sourceID)
        await tree.set("/", [Self.file("/a.flac"), Self.directory("/sub")])
        let rescan = await scan(tree, sourceID: sourceID, existing: initial.songs)
        XCTAssertFalse(rescan.failed)
        XCTAssertEqual(rescan.songs.map(\.id), initial.songs.filter { $0.filePath != "/b.flac" }.map(\.id))
        XCTAssertTrue(rescan.changes.isEmpty, "a removal is told by the encountered ids alone")
    }

    func testFailedDirectoryKeepsEveryExistingSong() async throws {
        let tree = makeTree()
        let sourceID = "prune-\(UUID().uuidString)"
        let initial = await scan(tree, sourceID: sourceID)
        // 一个目录列不出来:别的目录里少了的歌这一轮也不能删(读不全不算远端少了)。
        await tree.set("/", [Self.file("/b.flac"), Self.directory("/sub")])
        await tree.fail("/sub")
        let rescan = await scan(tree, sourceID: sourceID, existing: initial.songs)
        XCTAssertTrue(rescan.failed)
        XCTAssertEqual(Set(rescan.songs.map(\.id)), Set(initial.songs.map(\.id)))
    }

    /// 几个文件夹的列目录请求一起超时一次:这一轮最后再列一次就列出来了,整轮照常扫完,不用等几分钟后的续扫。
    func testFoldersThatTimeOutOnceAreListedAgainBeforeTheWalkEnds() async throws {
        let tree = Tree([
            "/": [Self.directory("/s1"), Self.directory("/s2"), Self.directory("/s3")],
            "/s1": [Self.file("/s1/x.flac"), Self.directory("/s1/deep")], "/s1/deep": [Self.file("/s1/deep/w.flac")],
            "/s2": [Self.file("/s2/y.flac")], "/s3": [Self.file("/s3/z.flac")],
        ])
        await tree.timeOut(["/s1", "/s2"], times: 1)
        let result = await walk(
            tree, sourceID: "retry-\(UUID().uuidString)", existing: [], identityIndex: SourceSyncIndex(),
            mutationRoot: nil, carriesSnapshot: true
        )
        XCTAssertFalse(result.failed)
        XCTAssertEqual(result.outcome, .complete)
        XCTAssertEqual(
            Set(result.snapshot.map(\.filePath)), ["/s1/x.flac", "/s1/deep/w.flac", "/s2/y.flac", "/s3/z.flac"]
        )
        let listed = await tree.listed
        XCTAssertEqual(listed, ["/", "/s1", "/s2", "/s3", "/s1", "/s1/deep", "/s2"])
    }

    /// 同一个文件夹连着超时三次,第四次列出来:整轮照常扫完。
    func testFolderThatTimesOutThreeTimesIsStillListedInTheSameWalk() async throws {
        let tree = makeTree()
        await tree.timeOut(["/sub"], times: 3)
        let result = await walk(
            tree, sourceID: "retry-\(UUID().uuidString)", existing: [], identityIndex: SourceSyncIndex(),
            mutationRoot: nil, carriesSnapshot: true
        )
        XCTAssertFalse(result.failed)
        XCTAssertEqual(result.outcome, .complete)
        XCTAssertEqual(Set(result.snapshot.map(\.filePath)), ["/a.flac", "/b.flac", "/sub/c.flac", "/sub/d.flac"])
        let listed = await tree.listed
        XCTAssertEqual(listed, ["/", "/sub", "/sub", "/sub", "/sub"])
    }

    /// 列完根目录以后整个源不应答了:不把剩下的文件夹一个个撞一遍,歇过几次还是不行就停下,没列的都留给续扫。
    func testSourceThatStopsAnsweringIsNotAskedForEveryFolderLeft() async throws {
        let folders = (0..<60).map { "/f\($0)" }
        let tree = Tree(["/": folders.map(Self.directory)])
        await tree.timeOut(folders, times: .max)
        let result = await walk(
            tree, sourceID: "silent-\(UUID().uuidString)", existing: [], identityIndex: SourceSyncIndex(),
            mutationRoot: nil, carriesSnapshot: true
        )
        XCTAssertTrue(result.failed)
        XCTAssertEqual(result.outcome, .incomplete)
        XCTAssertEqual(Set(result.pending), Set(folders))
        let asked = await tree.listed.count
        XCTAssertEqual(asked, 1 + 2 + 3, "the root, two folders, then one in each of three more rounds")
    }

    /// 读 CUE 时断一下:隔一会儿再读,照常分轨。存文件的那台一直不通时,第一个 CUE 试过几遍,后面的各试一次就算。
    func testCueReadsThatTimeOutAreTriedAgainWithoutWaitingForEverySheet() async throws {
        let names = ["d1", "d2", "d3"]
        var listings: [String: [RemoteFileItem]] = ["/": names.map { Self.directory("/\($0)") }]
        for name in names {
            listings["/\(name)"] = [Self.file("/\(name)/\(name).flac", size: 60_000), Self.file("/\(name)/\(name).cue", size: 120)]
        }
        let tree = Tree(listings)
        for name in names {
            await tree.write("/\(name)/\(name).cue", Data("""
            FILE "\(name).flac" WAVE
              TRACK 01 AUDIO
                TITLE "Harbor Dawn"
                INDEX 01 00:00:00
              TRACK 02 AUDIO
                TITLE "Cedar Wind"
                INDEX 01 02:30:00
            """.utf8))
        }
        let sourceID = "cue-retry-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: sourceID)) }
        func read(_ timeouts: Int) async -> (walk: Walk, attempts: Int) {
            try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: sourceID))
            let before = await tree.readAttempts
            await tree.timeOutReads(times: timeouts)
            let result = await walk(
                tree, sourceID: sourceID, existing: [], identityIndex: SourceSyncIndex(), mutationRoot: nil, carriesSnapshot: true
            )
            return (result, await tree.readAttempts - before)
        }

        let once = await read(1)
        XCTAssertFalse(once.walk.failed)
        XCTAssertEqual(once.walk.snapshot.filter(\.isCueTrack).count, 6)
        XCTAssertEqual(once.attempts, 4)

        let always = await read(.max)
        XCTAssertTrue(always.walk.failed)
        XCTAssertEqual(always.attempts, 4 + 1 + 1)
        XCTAssertEqual(Set(always.walk.pending), ["/d1", "/d2", "/d3"], "all three are left for the next run")
    }

    /// 一直超时的文件夹补列三次,一次比一次歇得久;还是列不出来就按没扫完收尾,已有的歌都留着。
    func testFolderThatKeepsTimingOutIsListedAFewTimesAndLeftForTheNextScan() async throws {
        let tree = makeTree()
        let sourceID = "retry-\(UUID().uuidString)"
        let initial = await scan(tree, sourceID: sourceID)
        await tree.timeOut(["/sub"], times: .max)
        let before = await tree.listed.count
        let result = await walk(
            tree, sourceID: sourceID, existing: initial.songs, identityIndex: initial.index,
            mutationRoot: nil, carriesSnapshot: true
        )
        XCTAssertTrue(result.failed)
        XCTAssertEqual(result.outcome, .incomplete)
        XCTAssertEqual(Set(result.snapshot.map(\.id)), Set(initial.songs.map(\.id)))
        let listed = await tree.listed.dropFirst(before)
        XCTAssertEqual(Array(listed), ["/", "/sub", "/sub", "/sub", "/sub"])
        XCTAssertEqual(result.pending, ["/sub"])
    }

    /// 账号没有某个子文件夹的读权限:跳过它、扫描扫完,别处的新歌照常进库,它下面以前扫进来的歌留着(身份索引在不在都一样)。
    func testDeniedChildFolderIsSkippedAndItsSongsAreKept() async throws {
        let tree = makeTree()
        let sourceID = "prune-\(UUID().uuidString)"
        let initial = await scan(tree, sourceID: sourceID)
        await tree.set("/", [Self.file("/a.flac"), Self.file("/e.flac"), Self.directory("/sub")])
        await tree.deny("/sub")
        for index in [SourceSyncIndex(), initial.index] {
            let rescan = await scan(tree, sourceID: sourceID, existing: initial.songs, identityIndex: index)
            XCTAssertFalse(rescan.failed, "one folder the account may not read must not fail the scan")
            XCTAssertEqual(Set(rescan.songs.map(\.filePath)), ["/a.flac", "/e.flac", "/sub/c.flac", "/sub/d.flac"])
        }
        let scanner = ConnectorScanner(connector: TreeConnector(tree: tree, sourceID: sourceID), sourceID: sourceID)
        for try await _ in await scanner.scan(directories: ["/"], existingSongs: initial.songs) {}
        let skipped = await scanner.skippedUnreadableDirectoryCount
        XCTAssertEqual(skipped, 1, "the source card says a folder was skipped")
    }

    func testDeniedSelectedRootStillFailsAndKeepsEverySong() async throws {
        let tree = makeTree()
        let sourceID = "prune-\(UUID().uuidString)"
        let initial = await scan(tree, sourceID: sourceID)
        await tree.deny("/")
        let rescan = await scan(tree, sourceID: sourceID, existing: initial.songs)
        XCTAssertTrue(rescan.failed, "the user has to fix the permission of the folder they picked")
        XCTAssertEqual(Set(rescan.songs.map(\.id)), Set(initial.songs.map(\.id)))
    }

    /// 子文件夹在扫描中途被删(SFTP、NFS、本地文件夹答「没有这个文件」也换成路径不在):丢掉它接着扫完,不整次失败。
    func testSignInRejectedMidScanStopsTheWalkAndKeepsEverySong() async throws {
        let tree = Tree([
            "/": [Self.file("/a.flac"), Self.directory("/s1"), Self.directory("/s2"), Self.directory("/s3")],
            "/s1": [Self.file("/s1/x.flac")], "/s2": [Self.file("/s2/y.flac")], "/s3": [Self.file("/s3/z.flac")],
        ])
        let sourceID = "prune-signin-\(UUID().uuidString)"
        let initial = await scan(tree, sourceID: sourceID)
        XCTAssertFalse(initial.failed)
        XCTAssertEqual(initial.songs.count, 4)

        await tree.signOut(["/s1", "/s2", "/s3"])
        let stopped = await scan(tree, sourceID: sourceID, existing: initial.songs, identityIndex: initial.index)
        XCTAssertTrue(stopped.failed)
        XCTAssertEqual(Set(stopped.songs.map(\.id)), Set(initial.songs.map(\.id)), "an aborted scan keeps every song")
        // scan() 跑快照与非快照两遍；每遍列完根、碰到第一个登录被拒的子文件夹就停，不再逐个去撞。
        let listedChildren = await tree.listed.filter { $0 != "/" }
        XCTAssertEqual(listedChildren.count, 2)
    }

    func testChildRemovedDuringTheScanIsDroppedAndTheScanFinishes() async throws {
        let tree = makeTree()
        let sourceID = "prune-\(UUID().uuidString)"
        let initial = await scan(tree, sourceID: sourceID)
        await tree.set("/", [Self.file("/a.flac"), Self.file("/b.flac"), Self.file("/e.flac"), Self.directory("/sub")])
        await tree.remove("/sub")
        let rescan = await scan(tree, sourceID: sourceID, existing: initial.songs, identityIndex: initial.index)
        XCTAssertFalse(rescan.failed)
        XCTAssertTrue(rescan.songs.contains { $0.filePath == "/e.flac" })
    }

    /// 群晖的 @eaDir、#recycle,Windows 的 $RECYCLE.BIN、System Volume Information 不列也不往下走;
    /// 以前的版本扫进曲库、落在里面的歌照旧留着,别处删掉的歌照常去掉。
    func testSystemFoldersAreNotListedAndSongsIndexedInsideThemAreKept() async throws {
        let tree = Tree([
            "/": [Self.file("/a.flac"), Self.file("/b.flac"), Self.directory("/@eaDir"), Self.directory("/#recycle"),
                  Self.directory("/$RECYCLE.BIN"), Self.directory("/System Volume Information"), Self.directory("/sub")],
            "/sub": [Self.file("/sub/c.flac"), Self.directory("/sub/@eaDir")],
            "/#recycle": [Self.file("/#recycle/old.flac")],
        ])
        await tree.deny("/$RECYCLE.BIN")
        await tree.deny("/System Volume Information")
        let sourceID = "prune-\(UUID().uuidString)"
        let olderScan = Song(id: "older-recycled", title: "Old", fileFormat: .flac, filePath: "/#recycle/old.flac",
                             sourceID: sourceID)
        let initial = await scan(tree, sourceID: sourceID, existing: [olderScan])
        XCTAssertFalse(initial.failed)
        XCTAssertEqual(Set(initial.songs.map(\.filePath)), ["/a.flac", "/b.flac", "/sub/c.flac", "/#recycle/old.flac"])
        let listed = await tree.listed
        XCTAssertEqual(Set(listed), ["/", "/sub"], "system folders are never listed")

        await tree.set("/", [Self.file("/a.flac"), Self.directory("/#recycle"), Self.directory("/sub")])
        let rescan = await scan(tree, sourceID: sourceID, existing: initial.songs, identityIndex: initial.index)
        XCTAssertFalse(rescan.failed)
        XCTAssertEqual(Set(rescan.songs.map(\.filePath)), ["/a.flac", "/sub/c.flac", "/#recycle/old.flac"])
    }

    func testChangedFileIsReplacedInPlace() async throws {
        let tree = makeTree()
        let sourceID = "prune-\(UUID().uuidString)"
        let initial = await scan(tree, sourceID: sourceID)
        await tree.set("/", [Self.file("/a.flac"), Self.file("/b.flac", size: 2_000), Self.directory("/sub")])
        let rescan = await scan(tree, sourceID: sourceID, existing: initial.songs)
        XCTAssertFalse(rescan.failed)
        XCTAssertEqual(rescan.songs.map(\.id), initial.songs.map(\.id))
        XCTAssertEqual(rescan.songs.first { $0.filePath == "/b.flac" }?.fileSize, 2_000)
        XCTAssertEqual(
            rescan.songs.first { $0.filePath == "/b.flac" }?.dateAdded,
            initial.songs.first { $0.filePath == "/b.flac" }?.dateAdded
        )
        XCTAssertEqual(rescan.changes.map(\.filePath), ["/b.flac"])
    }

    func testNewFileComesAfterTheExistingSongs() async throws {
        let tree = makeTree()
        let sourceID = "prune-\(UUID().uuidString)"
        let initial = await scan(tree, sourceID: sourceID)
        await tree.set("/sub", [Self.file("/sub/c.flac"), Self.file("/sub/d.flac"), Self.file("/sub/e.flac")])
        let rescan = await scan(tree, sourceID: sourceID, existing: initial.songs)
        XCTAssertFalse(rescan.failed)
        XCTAssertEqual(Array(rescan.songs.prefix(initial.songs.count)).map(\.id), initial.songs.map(\.id))
        XCTAssertEqual(rescan.songs.last?.filePath, "/sub/e.flac")
        XCTAssertEqual(rescan.songs.count, initial.songs.count + 1)
        XCTAssertEqual(rescan.changes.map(\.filePath), ["/sub/e.flac"])
    }

    /// 按提供方 id 认条目的文件挪了地方:还是那首歌,换了路径的行作为改动交出来,旧路径不算删。
    func testMovedFileKeepsItsSongAndIsHandedOverAsAChange() async throws {
        let tree = Tree([
            "/": [Self.file("/a.flac", providerID: "id-a"), Self.directory("/sub")],
            "/sub": [Self.file("/sub/c.flac", providerID: "id-c")],
        ])
        let sourceID = "prune-\(UUID().uuidString)"
        let initial = await scan(tree, sourceID: sourceID)
        let moved = try XCTUnwrap(initial.songs.first { $0.filePath == "/a.flac" })
        await tree.set("/", [Self.directory("/sub")])
        await tree.set("/sub", [Self.file("/sub/c.flac", providerID: "id-c"), Self.file("/sub/a.flac", providerID: "id-a")])
        let rescan = await scan(tree, sourceID: sourceID, existing: initial.songs, identityIndex: initial.index)
        XCTAssertFalse(rescan.failed)
        XCTAssertEqual(Set(rescan.songs.map(\.id)), Set(initial.songs.map(\.id)))
        XCTAssertEqual(rescan.songs.first { $0.id == moved.id }?.filePath, "/sub/a.flac")
        XCTAssertEqual(rescan.changes.map(\.id), [moved.id])
    }

    /// CUE 分轨里有本机隐藏的(走查拿它们当已有的歌):镜像没变时一行都不交,镜像没了才都不再遇到。
    func testCueTracksIncludingHiddenOnesAreEncounteredWithoutChanges() async throws {
        let cue = Data("""
        FILE "image.flac" WAVE
          TRACK 01 AUDIO
            TITLE "First Light"
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            TITLE "Evening Walk"
            INDEX 01 03:00:00
        """.utf8)
        let tree = Tree([
            "/": [Self.file("/a.flac"), Self.file("/image.flac", size: 50_000), Self.file("/image.cue", size: Int64(cue.count))],
        ])
        await tree.write("/image.cue", cue)
        let sourceID = "prune-\(UUID().uuidString)"
        let initial = await scan(tree, sourceID: sourceID)
        XCTAssertFalse(initial.failed)
        let tracks = initial.songs.filter(\.isCueTrack)
        XCTAssertEqual(tracks.count, 2)
        // 资料库里只剩一条分轨、另一条是本机隐藏的:两条都作为已有的歌交给走查,顺序是库里的在前。
        let existing = initial.songs.filter { $0.id != tracks[1].id } + [tracks[1]]
        let rescan = await scan(tree, sourceID: sourceID, existing: existing, identityIndex: initial.index)
        XCTAssertFalse(rescan.failed)
        XCTAssertEqual(Set(rescan.songs.map(\.id)), Set(initial.songs.map(\.id)))
        XCTAssertTrue(rescan.changes.isEmpty)

        await tree.set("/", [Self.file("/a.flac")])
        let removed = await scan(tree, sourceID: sourceID, existing: existing, identityIndex: initial.index)
        XCTAssertFalse(removed.failed)
        XCTAssertEqual(removed.songs.map(\.filePath), ["/a.flac"])
        XCTAssertTrue(removed.changes.isEmpty)
    }

    /// 旧版本把挪进根目录的歌只存了文件名:走查开始前修成完整路径。修过的行即使这一轮没有别的改动可记
    /// (它在一个列不出来、当作缺失的子目录里,只是被保住),也要作为改动交出来 —— 原来靠整份终态快照带进库。
    func testRootRepairedRowKeptUnderAMissingChildIsHandedOverAsAChange() async throws {
        let tree = Tree(["/": [Self.file("/a.flac"), Self.directory("/home")]])
        await tree.remove("/home")
        let sourceID = "prune-\(UUID().uuidString)"
        let legacy = Song(id: "legacy-row", title: "Moved", fileFormat: .flac, filePath: "moved.flac", sourceID: sourceID)
        let result = await scan(tree, sourceID: sourceID, existing: [legacy], mutationRoot: "/home")
        XCTAssertFalse(result.failed)
        XCTAssertEqual(result.songs.first { $0.id == legacy.id }?.filePath, "/home/moved.flac")
        XCTAssertEqual(result.changes.first { $0.id == legacy.id }?.filePath, "/home/moved.flac")
    }

    /// 一张八轨的整轨表,最后一行后面照有些抓轨软件的写法补一个 NUL。名字都是虚构的。
    private static func discSheet(tracks: Int = 8, titled prefix: String = "Sample Track") -> Data {
        var lines = ["TITLE \"Sample Album\"", "FILE \"Sample.wav\" WAVE"]
        for track in 1...tracks {
            let start = (track - 1) * 200
            lines += [String(format: "  TRACK %02d AUDIO", track), "    TITLE \"\(prefix) \(track)\"",
                      String(format: "    INDEX 01 %02d:%02d:00", start / 60, start % 60)]
        }
        return Data((lines.joined(separator: "\r\n") + "\u{0}").utf8)
    }

    /// `/disc` 里一张整轨镜像和它的表,`/other` 里一首不相干的歌。
    private func discTree(sheet: Data, listedSheetSize: Int? = nil) async -> Tree {
        let tree = Tree([
            "/": [Self.directory("/disc"), Self.directory("/other")],
            "/disc": [Self.file("/disc/Sample.wav", size: 280_955_852),
                      Self.file("/disc/Sample.cue", size: Int64(listedSheetSize ?? sheet.count))],
            "/other": [Self.file("/other/a.flac")],
        ])
        await tree.write("/disc/Sample.cue", sheet)
        return tree
    }

    private func discTracks(_ songs: [Song]) -> [Song] {
        songs.filter(\.isCueTrack).sorted { ($0.cueStartTime ?? 0) < ($1.cueStartTime ?? 0) }
    }

    /// 一张 .cue 这一轮读不出来:它切的八轨原样留着,别的文件夹照常扫完,不会停在这里、下次又从这里开始;服务器不肯给的
    /// 记下数,源卡片上说一句。断网不算:文件夹留给下一次扫描,已有的歌一首不动。
    func testUnreadableSheetKeepsItsTracksAndTheRestOfTheScanGoesOn() async throws {
        let refused = RemoteMetadataHTTPStatusError(service: "WebDAV", statusCode: 403)
        let failures: [(String, MusicSourceType, any Error)] = [
            ("refused or open elsewhere", .smb, SourceError.authenticationFailed),
            ("cannot be opened", .smb, SourceError.connectionFailed("SMB")),
            ("gone", .webdav, SourceError.fileNotFound("/disc/Sample.cue")),
            ("empty reply", .smb, RemoteLocationUnreadableError(path: "/disc/Sample.cue", operation: "read")),
            ("no permission", .nfs, POSIXError(.EACCES)),
            ("forbidden", .webdav, refused),
        ]
        for (label, type, error) in failures {
            let tree = await discTree(sheet: Self.discSheet())
            let sourceID = "prune-unread-\(UUID().uuidString)"
            defer { try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: sourceID)) }
            let initial = await scan(tree, sourceID: sourceID, type: type)
            XCTAssertEqual(discTracks(initial.songs).map(\.title), (1...8).map { "Sample Track \($0)" }, label)
            XCTAssertEqual(initial.refusedSheets, 0, label)

            try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: sourceID))
            await tree.failReads(of: "/disc/Sample.cue", with: error)
            await tree.set("/other", [Self.file("/other/a.flac"), Self.file("/other/b.flac")])
            for index in [initial.index, SourceSyncIndex()] {
                let rescan = await scan(tree, sourceID: sourceID, type: type, existing: initial.songs, identityIndex: index)
                XCTAssertFalse(rescan.failed, label)
                XCTAssertEqual(rescan.refusedSheets, 1, label)
                XCTAssertEqual(discTracks(rescan.songs).map(\.id), discTracks(initial.songs).map(\.id), label)
                XCTAssertFalse(rescan.songs.contains { $0.filePath == "/disc/Sample.wav" && !$0.isCueTrack }, label)
                XCTAssertTrue(rescan.songs.contains { $0.filePath == "/other/b.flac" }, label)
            }
            let changedFolders = try await ConnectorScanner(
                connector: TreeConnector(tree: tree, sourceID: sourceID), sourceID: sourceID, sourceType: type
            ).reconcileChangedDirectories(["/disc"], deletedStableKeys: [], existingSongs: initial.songs,
                                          existingIndex: initial.index, scanEpoch: 2)
            XCTAssertTrue(changedFolders.removedSongIDs.isEmpty, label)

            await tree.failReads(of: "/disc/Sample.cue", with: URLError(.timedOut))
            let offline = await scan(tree, sourceID: sourceID, type: type, existing: initial.songs, identityIndex: initial.index)
            XCTAssertTrue(offline.failed, "a dropped connection still leaves the folder for the next scan")
            XCTAssertTrue(Set(offline.songs.map(\.id)).isSuperset(of: initial.songs.map(\.id)))
        }
    }

    /// FTP 断了线报的也是「连接失败」,说的不是这一个文件:文件夹留给下一次扫描,新的一张盘不会先当成一首很长的歌入库。
    /// SMB 才拿这两样说一个打不开的文件;WebDAV 跳到别处才被拒的可能是下载地址过期。
    func testADroppedConnectionIsNotTakenForAnUnreadableSheet() async throws {
        let lost = FTPSource.sourceError(for: FTPClientError.connectionClosed, path: "/disc/Sample.cue", isDirectory: false)
        let redirected = RemoteMetadataHTTPStatusError(service: "WebDAV", statusCode: 403, followedRedirect: true)
        let failures: [(MusicSourceType, any Error)] = [
            (.ftp, lost), (.ftp, SourceError.authenticationFailed), (.webdav, redirected),
        ]
        for (type, error) in failures {
            let tree = await discTree(sheet: Self.discSheet())
            await tree.failReads(of: "/disc/Sample.cue", with: error)
            let sourceID = "prune-lost-\(UUID().uuidString)"
            defer { try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: sourceID)) }
            let first = await scan(tree, sourceID: sourceID, type: type)
            XCTAssertTrue(first.failed, "\(error)")
            XCTAssertFalse(first.songs.contains { $0.filePath == "/disc/Sample.wav" }, "\(error)")
            XCTAssertEqual(first.refusedSheets, 0)
            XCTAssertFalse(ConnectorScanner.concernsOnlyOneFile(error, sourceType: type))
        }
        XCTAssertTrue(ConnectorScanner.concernsOnlyOneFile(lost, sourceType: .smb))
        XCTAssertFalse(ConnectorScanner.concernsOnlyOneFile(lost, sourceType: nil))
    }

    /// 网盘的下载节点遇到超出文件末尾的区间不切,直接回整个文件,读取器按「不认区间」报错:.cue 只按列表里的大小要,
    /// 整个文件夹不会因此失败。读回来的就是整份,没变就不再下载,哪怕最后一行不是 INDEX。
    func testCloudDriveSheetIsReadAtItsListedSizeAndReused() async throws {
        let sheet = Self.discSheet() + Data("\r\nREM DISCID 0C1D2E3F\r\n".utf8)
        for type in [MusicSourceType.aliyunDrive, .pan115, .openList, .s3] {
            let tree = await discTree(sheet: sheet)
            await tree.refuseReadsPastTheEnd(with: CloudDriveError.apiError(200, "Server ignored byte-range request"))
            let sourceID = "prune-exact-\(UUID().uuidString)"
            defer { try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: sourceID)) }
            // 旧版本按列表里的大小读过、留下的原文。
            let item = Self.file("/disc/Sample.cue", size: Int64(sheet.count))
            await CueSheetScanCache(directory: CueSheetScanCache.directory(sourceID: sourceID)).storeSheet(
                sheet, path: item.path,
                version: CueSheetScanCache.FileVersion(size: item.size, modifiedDate: item.modifiedDate, revision: item.revision),
                requestedLength: item.size
            )
            await tree.failReads(of: item.path, with: CloudDriveError.downloadQuotaExceeded(service: "Sample", detail: ""))
            let reused = await scan(tree, sourceID: sourceID, type: type)
            XCTAssertEqual(discTracks(reused.songs).count, 8, "\(type): the kept sheet needs no download")

            try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: sourceID))
            await tree.failReads(of: item.path, with: nil)
            let result = await scan(tree, sourceID: sourceID, type: type)
            XCTAssertFalse(result.failed, "\(type)")
            XCTAssertEqual(discTracks(result.songs).compactMap(\.trackNumber), Array(1...8), "\(type)")
        }
    }

    /// WebDAV 后面接着网盘的下载节点时,超出末尾的区间也可能整个被拒,或者应答对不上:按列表里的大小再要一次。
    func testWebDAVSheetFallsBackToItsListedSizeWhenALongerReadIsRefused() async throws {
        let answers: [any Error] = [
            RemoteMetadataHTTPStatusError(service: "WebDAV", statusCode: 416),
            RemoteMetadataHTTPStatusError(service: "WebDAV", statusCode: 403, followedRedirect: true),
            MetadataRangeReadError.invalidRangeResponse,
        ]
        for answer in answers {
            let tree = await discTree(sheet: Self.discSheet())
            await tree.refuseReadsPastTheEnd(with: answer)
            let sourceID = "prune-fallback-\(UUID().uuidString)"
            defer { try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: sourceID)) }
            let result = await scan(tree, sourceID: sourceID, type: .webdav)
            XCTAssertFalse(result.failed, "\(answer)")
            XCTAssertEqual(discTracks(result.songs).count, 8, "\(answer)")
        }
        XCTAssertFalse(ConnectorScanner.refusesReadPastEnd(RemoteMetadataHTTPStatusError(service: "WebDAV", statusCode: 404)))
        XCTAssertFalse(ConnectorScanner.refusesReadPastEnd(URLError(.timedOut)))
    }

    /// 表的内容坏了,分轨也留着;表删掉了才并回一首,和原来一样。
    func testBrokenSheetKeepsItsTracksUntilTheSheetIsDeleted() async throws {
        let tree = await discTree(sheet: Self.discSheet())
        let sourceID = "prune-broken-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: sourceID)) }
        let initial = await scan(tree, sourceID: sourceID)
        await tree.write("/disc/Sample.cue", Data("half written".utf8))
        await tree.set("/disc", [Self.file("/disc/Sample.wav", size: 280_955_852), Self.file("/disc/Sample.cue", size: 12)])
        let broken = await scan(tree, sourceID: sourceID, existing: initial.songs, identityIndex: initial.index)
        XCTAssertEqual(discTracks(broken.songs).map(\.id), discTracks(initial.songs).map(\.id))

        await tree.set("/disc", [Self.file("/disc/Sample.wav", size: 280_955_852)])
        let unsplit = await scan(tree, sourceID: sourceID, existing: broken.songs, identityIndex: broken.index)
        XCTAssertEqual(unsplit.songs.filter { $0.filePath == "/disc/Sample.wav" }.map(\.isCueTrack), [false])
    }

    /// 一个文件夹里两张盘,还有一份一直解析不了的旧表:第一张盘的表删掉了就并回一首,不因为那份旧表一直留着;第二张盘不受影响。
    /// 旧表是没读到内容(不是内容坏了)时说不准它是不是改了名的那一份,读到之前先留着。
    func testABrokenSheetOnlyKeepsTheTracksItCut() async throws {
        func sheet(_ image: String) -> Data {
            Data(String(decoding: Self.discSheet(tracks: 3), as: UTF8.self).replacingOccurrences(of: "Sample.wav", with: image).utf8)
        }
        let discs = [Self.file("/disc/One.wav", size: 90_000_000), Self.file("/disc/Two.wav", size: 80_000_000)]
        let two = Self.file("/disc/Two.cue", size: Int64(sheet("Two.wav").count)), old = Self.file("/disc/Old.cue", size: 12)
        for refused in [false, true] {
            let tree = Tree([
                "/": [Self.directory("/disc")],
                "/disc": discs + [Self.file("/disc/One.cue", size: Int64(sheet("One.wav").count)), two, old],
            ])
            await tree.write("/disc/One.cue", sheet("One.wav"))
            await tree.write("/disc/Two.cue", sheet("Two.wav"))
            await tree.write("/disc/Old.cue", Data("half written".utf8))
            if refused { await tree.failReads(of: "/disc/Old.cue", with: SourceError.authenticationFailed) }
            let sourceID = "prune-discs-\(UUID().uuidString)"
            defer { try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: sourceID)) }
            let initial = await scan(tree, sourceID: sourceID, type: .smb)
            XCTAssertEqual(discTracks(initial.songs).count, 6)

            await tree.set("/disc", discs + [two, old])
            let rescan = await scan(tree, sourceID: sourceID, type: .smb, existing: initial.songs, identityIndex: initial.index)
            XCTAssertFalse(rescan.failed)
            XCTAssertEqual(rescan.songs.filter { $0.filePath == "/disc/One.wav" }.map(\.isCueTrack), refused ? [true, true, true] : [false])
            XCTAssertEqual(rescan.songs.filter { $0.filePath == "/disc/Two.wav" }.map(\.isCueTrack), [true, true, true])
        }
    }

    /// 读回来的 .cue 断在半路:再读一次;还是不全就沿用原来的分轨。照半份内容解析会少最后几轨。
    func testSheetCutOffInTransitNeverDropsTheLastTracks() async throws {
        let sheet = Self.discSheet()
        let tree = await discTree(sheet: sheet)
        let sourceID = "prune-cut-\(UUID().uuidString)"
        let cache = CueSheetScanCache.directory(sourceID: sourceID)
        defer { try? FileManager.default.removeItem(at: cache) }
        await tree.cutReads(of: "/disc/Sample.cue", to: [sheet.count / 2])
        let initial = await scan(tree, sourceID: sourceID, type: .smb)
        XCTAssertEqual(discTracks(initial.songs).count, 8, "the second read brings the whole sheet")

        // scan() 每次走两遍,每遍读两次都不全。
        let short = [sheet.count / 2, sheet.count / 2 + 9]
        for existing in [initial.songs, []] {
            try? FileManager.default.removeItem(at: cache)
            await tree.cutReads(of: "/disc/Sample.cue", to: short + short)
            let rescan = await scan(tree, sourceID: sourceID, type: .smb, existing: existing,
                                    identityIndex: existing.isEmpty ? SourceSyncIndex() : initial.index)
            XCTAssertFalse(rescan.failed)
            XCTAssertEqual(rescan.refusedSheets, 0, "a sheet cut off in transit is no reason to send the user looking at permissions")
            XCTAssertEqual(discTracks(rescan.songs).map(\.id), discTracks(existing).map(\.id), "no album with its end missing")
        }
    }

    /// 列表里 .cue 的大小比文件慢一步:正好按那个大小读会截掉末尾,少的就是最后一轨,再刷新也一样。
    func testSheetIsReadPastAListedSizeThatLagsBehindTheFile() async throws {
        let sheet = Self.discSheet()
        let tree = await discTree(sheet: sheet, listedSheetSize: sheet.count - 30)
        let sourceID = "prune-lag-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: sourceID)) }
        let result = await scan(tree, sourceID: sourceID, type: .smb)
        XCTAssertEqual(discTracks(result.songs).compactMap(\.trackNumber), Array(1...8))
    }

    /// 同一张镜像配了两份切法不同的表,其中一份这一轮没读出来:两份切的分轨都留着。
    func testTracksOfAnUnreadSecondSheetStayBesideTheReadableOne() async throws {
        let tree = await discTree(sheet: Self.discSheet())
        let second = Self.discSheet(tracks: 3, titled: "Sample Medley")
        await tree.write("/disc/Medley.cue", second)
        await tree.set("/disc", [Self.file("/disc/Sample.wav", size: 280_955_852),
                                 Self.file("/disc/Sample.cue", size: Int64(Self.discSheet().count)),
                                 Self.file("/disc/Medley.cue", size: Int64(second.count))])
        let sourceID = "prune-second-\(UUID().uuidString)"
        let cache = CueSheetScanCache.directory(sourceID: sourceID)
        defer { try? FileManager.default.removeItem(at: cache) }
        let initial = await scan(tree, sourceID: sourceID, type: .smb)
        XCTAssertEqual(discTracks(initial.songs).count, 11)
        try? FileManager.default.removeItem(at: cache)
        await tree.failReads(of: "/disc/Medley.cue", with: SourceError.authenticationFailed)
        let rescan = await scan(tree, sourceID: sourceID, type: .smb, existing: initial.songs, identityIndex: initial.index)
        XCTAssertFalse(rescan.failed, "a failed folder keeps every row anyway and would prove nothing")
        XCTAssertEqual(Set(discTracks(rescan.songs).map(\.id)), Set(discTracks(initial.songs).map(\.id)))
    }

    func testDownloadQuotaExhaustedShortCircuitsCueReadsRetainsTracksAndRecoversOnReconcile() async throws {
        func cueData(_ imageName: String, _ t1: String, _ t2: String) -> Data {
            Data("""
            FILE "\(imageName)" WAVE
              TRACK 01 AUDIO
                TITLE "\(t1)"
                INDEX 01 00:00:00
              TRACK 02 AUDIO
                TITLE "\(t2)"
                INDEX 01 02:30:00
            """.utf8)
        }
        let cue1 = cueData("disc1.flac", "Harbor Dawn", "Cedar Wind")
        let cue2 = cueData("disc2.flac", "North Ridge", "Silver Tide")
        let cue3 = cueData("disc3.flac", "Quiet Valley", "Lantern Step")
        let tree = Tree([
            "/": [Self.file("/solo.flac"), Self.directory("/d1"), Self.directory("/d2"), Self.directory("/d3")],
            "/d1": [Self.file("/d1/disc1.flac", size: 60_000), Self.file("/d1/disc1.cue", size: Int64(cue1.count))],
            "/d2": [],
            "/d3": [],
        ])
        await tree.write("/d1/disc1.cue", cue1)
        await tree.write("/d2/disc2.cue", cue2)
        await tree.write("/d3/disc3.cue", cue3)

        let sourceID = "prune-quota-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: sourceID)) }
        let initial = await scan(tree, sourceID: sourceID)
        XCTAssertFalse(initial.failed)
        let d1CueTracks = initial.songs.filter { $0.filePath == "/d1/disc1.flac" && $0.isCueTrack }
        XCTAssertEqual(d1CueTracks.map(\.title), ["Harbor Dawn", "Cedar Wind"])

        // 模拟多端同步或缓存失效后遇到云盘下载流量不足:d1 已有分轨但本地无 CUE 缓存,d2/d3 新增整轨+CUE。
        try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: sourceID))
        await tree.set("/d2", [Self.file("/d2/disc2.flac", size: 70_000), Self.file("/d2/disc2.cue", size: Int64(cue2.count))])
        await tree.set("/d3", [Self.file("/d3/disc3.flac", size: 80_000), Self.file("/d3/disc3.cue", size: Int64(cue3.count))])
        await tree.setQuotaExhausted(true)

        let quotaScan = await scan(tree, sourceID: sourceID, existing: initial.songs, identityIndex: initial.index)
        XCTAssertFalse(quotaScan.failed)
        XCTAssertEqual(quotaScan.refusedSheets, 0, "the card already says the drive is out of traffic")
        // scan() 内部跑了快照与非快照两遍,每遍对三个未缓存 CUE 目录只发 1 次范围读请求。
        let attempts = await tree.readAttempts
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(
            Set(quotaScan.songs.filter { $0.filePath == "/d1/disc1.flac" }.map(\.id)),
            Set(d1CueTracks.map(\.id))
        )
        XCTAssertTrue(quotaScan.songs.contains { $0.filePath == "/solo.flac" })
        let provisionalD2 = try XCTUnwrap(quotaScan.songs.first { $0.filePath == "/d2/disc2.flac" && !$0.isCueTrack })
        let provisionalD3 = try XCTUnwrap(quotaScan.songs.first { $0.filePath == "/d3/disc3.flac" && !$0.isCueTrack })
        for item in quotaScan.index.values where ["/d1/disc1.flac", "/d2/disc2.flac", "/d3/disc3.flac"].contains(item.path) {
            XCTAssertEqual(item.sidecarFingerprint, "quota-pending-cue")
        }

        // 流量恢复后对账这些目录:原先暂按整首入库的 d2/d3 自动拆回分轨并移除整首占位,d1 继续保持两条分轨。
        await tree.setQuotaExhausted(false)
        let scanner = ConnectorScanner(connector: TreeConnector(tree: tree, sourceID: sourceID), sourceID: sourceID)
        let reconciled = try await scanner.reconcileChangedDirectories(
            ["/d1", "/d2", "/d3"], deletedStableKeys: [], existingSongs: quotaScan.songs,
            existingIndex: quotaScan.index, scanEpoch: 2
        )
        XCTAssertTrue(reconciled.removedSongIDs.contains(provisionalD2.id))
        XCTAssertTrue(reconciled.removedSongIDs.contains(provisionalD3.id))
        XCTAssertEqual(reconciled.songs.filter { $0.filePath == "/d1/disc1.flac" && $0.isCueTrack }.count, 2)
        let d2Tracks = reconciled.songs.filter { $0.filePath == "/d2/disc2.flac" && $0.isCueTrack }.sorted { ($0.trackNumber ?? 0) < ($1.trackNumber ?? 0) }
        let d3Tracks = reconciled.songs.filter { $0.filePath == "/d3/disc3.flac" && $0.isCueTrack }.sorted { ($0.trackNumber ?? 0) < ($1.trackNumber ?? 0) }
        let quotaError = CloudDriveError.downloadQuotaExceeded(service: "123 云盘", detail: "自用下载流量不足，请购买自用下载流量或套餐")
        XCTAssertFalse(quotaError.localizedDescription.contains("下月"))
        XCTAssertFalse(quotaError.localizedDescription.contains("next month"))
        XCTAssertEqual(d2Tracks.map(\.title), ["North Ridge", "Silver Tide"])
        XCTAssertEqual(d3Tracks.map(\.title), ["Quiet Valley", "Lantern Step"])
    }
}

/// 列一个文件夹时各协议答的「没有权限」「没有这个文件夹」都换成扫描认得的说法(跳过它 / 照常丢掉);
/// 账号层面的登录被拒、连不上照旧是原来的错误。
final class ScanFolderFailureMappingTests: XCTestCase {
    private func assertDenied(_ error: Error, _ path: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let unreadable = error as? RemoteLocationUnreadableError else {
            return XCTFail("expected a folder the scan skips, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(unreadable.reason, .accessDenied, file: file, line: line)
        XCTAssertEqual(unreadable.path, path, file: file, line: line)
        XCTAssertTrue(ScanDirectoryFailureKind.isUnreadable(error), file: file, line: line)
        XCTAssertFalse(RemoteDirectoryTransportErrorPolicy.isRetryable(error), "a refusal is not retried", file: file, line: line)
        XCTAssertEqual(MetadataWriteFailurePolicy.denial(error), .permissionDenied, file: file, line: line)
        XCTAssertEqual(error.localizedDescription, String(localized: "auth_permission_denied"), file: file, line: line)
    }

    private func assertMissing(_ error: Error, _ path: String, file: StaticString = #filePath, line: UInt = #line) {
        guard case SourceError.pathNotFound(let missing)? = error as? SourceError else {
            return XCTFail("expected a missing folder, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(missing, path, file: file, line: line)
        XCTAssertTrue(ScanDirectoryFailureKind.isMissingPath(error), file: file, line: line)
    }

    private func assertAuthenticationFailed(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case SourceError.authenticationFailed? = error as? SourceError else {
            return XCTFail("expected an authentication failure, got \(error)", file: file, line: line)
        }
    }

    func testSourceWideFailuresAreRecognizedAcrossConnectors() {
        let quota = CloudDriveError.downloadQuotaExceeded(service: "123 云盘", detail: "")
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(SourceError.authenticationFailed), .signInRejected)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(SynologyError.notLoggedIn), .signInRejected)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(CloudDriveError.tokenRefreshFailed("revoked")), .signInRejected)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(CloudDriveError.apiError(401, "")), .signInRejected)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(HTTPResponseFailure(statusCode: 401)), .signInRejected)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(CloudDriveError.credentialTemporarilyUnavailable(-25308)), .credentialUnavailable)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(CloudDriveError.permissionDenied(.accountAccess)), .accountAccessDenied)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(HTTPResponseFailure(statusCode: 429)), .rateLimited)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(CloudDriveError.rateLimited), .rateLimited)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(quota), .downloadQuotaExhausted)
        XCTAssertTrue(ConnectorScanner.stopsRemoteReads(quota))
        XCTAssertEqual(ConnectorScanner.stopsWalk(quota), .downloadQuotaExhausted, "a listing refused for quota stops the walk")
        XCTAssertFalse(ConnectorScanner.stopsRemoteReads(SourceError.authenticationFailed))
        // 只关一个文件夹、一个文件的照旧接着扫。
        XCTAssertNil(ConnectorScanner.sourceWideFailure(CloudDriveError.permissionDenied(.fileRead)))
        XCTAssertNil(ConnectorScanner.stopsWalk(RemoteLocationUnreadableError.accessDenied("/Music/Private")))
        XCTAssertNil(ConnectorScanner.stopsWalk(SourceError.pathNotFound("/Music/Gone")))
        XCTAssertNil(ConnectorScanner.stopsWalk(HTTPResponseFailure(statusCode: 500)))
    }

    @MainActor
    func testDeferredQuotaNoticeNamesTheDriveAndKeepsAnEarlierNotice() {
        let noted = ScanService.ScanState().notingDeferredDownloadQuotaReads(service: "123 云盘")
        XCTAssertEqual(
            noted.reconciliationMessage,
            String(format: String(localized: "scan_download_quota_deferred_reads_format"), "123 云盘")
        )
        var earlier = ScanService.ScanState()
        earlier.reconciliationMessage = "pending removal"
        XCTAssertEqual(earlier.notingDeferredDownloadQuotaReads(service: "123 云盘").reconciliationMessage, "pending removal")
        XCTAssertEqual(ScanService.ScanState().notingRefusedSheets(3).reconciliationMessage,
                       String(format: String(localized: "scan_refused_cue_sheets_format"), 3))
        XCTAssertEqual(earlier.notingRefusedSheets(3).reconciliationMessage, "pending removal")
        XCTAssertNil(ScanService.ScanState().notingRefusedSheets(0).reconciliationMessage)
    }

    func testSMBListingRefusalSkipsTheFolderButOtherRefusalsStayAuthenticationFailures() {
        assertDenied(SMBSource.mapSMBError(POSIXError(.EACCES), listingPath: "/Share/System Volume Information"),
                     "/Share/System Volume Information")
        assertDenied(SMBSource.mapSMBError(POSIXError(.EPERM), listingPath: "/Share/Private"), "/Share/Private")
        assertMissing(SMBSource.mapSMBError(POSIXError(.ENOENT), listingPath: "/Share/Gone"), "/Share/Gone")
        // 连接(登录、连共享)和读文件时的「没有权限」照旧是认证失败。
        assertAuthenticationFailed(SMBSource.mapSMBError(POSIXError(.EACCES)))
        let emptyReply = RemoteLocationUnreadableError(path: "/Share/A", operation: "list")
        XCTAssertEqual(emptyReply.reason, .emptyReply)
        XCTAssertNil(MetadataWriteFailurePolicy.denial(emptyReply))
    }

    func testSFTPListingStatusesBecomeASkippedOrMissingFolder() {
        let denied = SFTPStatusError(code: .permissionDenied, message: "Permission denied", languageTag: "en")
        let missing = SFTPStatusError(code: .noSuchFile, message: "No such file", languageTag: "en")
        assertDenied(SFTPSource.listingError(denied, path: "/srv/music/lost+found"), "/srv/music/lost+found")
        assertMissing(SFTPSource.listingError(missing, path: "/srv/music/Gone"), "/srv/music/Gone")
        assertAuthenticationFailed(SFTPSource.listingError(SFTPError.authenticationFailed, path: "/"))
    }

    /// FTP 数据连接一时没建起来(超时、425)再试一次;登录被拒(530)、路径不在(550)再试也一样,不重来。
    func testFTPRetriesADataConnectionFailureOnceButNotARefusal() {
        for failure in [FTPClientError.dataConnectionFailed("10.0.0.2:50000 refused"), .timedOut("data connection"),
                        .replyFailure(command: "LIST", code: 425, message: "Can't open data connection")] {
            let mapped = FTPSource.sourceError(for: failure, path: "/Music/A", isDirectory: true)
            XCTAssertFalse(FTPSource.isPermanentDirectoryError(mapped), "\(failure)")
        }
        let missing = FTPSource.sourceError(for: FTPClientError.replyFailure(command: "LIST", code: 550, message: "No such directory"),
                                            path: "/Music/Gone", isDirectory: true)
        assertMissing(missing, "/Music/Gone")
        XCTAssertTrue(FTPSource.isPermanentDirectoryError(missing))
        let login = FTPSource.sourceError(for: FTPClientError.replyFailure(command: "PASS", code: 530, message: "Login incorrect"),
                                          path: "/", isDirectory: true)
        assertAuthenticationFailed(login)
        XCTAssertTrue(FTPSource.isPermanentDirectoryError(login))
    }

    func testNFSListingErrorsBecomeASkippedOrMissingFolder() {
        let denied = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSLocalizedDescriptionKey: "NFSv3 opendir failed (-13)"])
        assertDenied(NFSSource.listingError(denied, exportPath: "/volume1/music", relativePath: "/lost+found"),
                     "/volume1/music/lost+found")
        let missing = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        assertMissing(NFSSource.listingError(missing, exportPath: "/volume1/music", relativePath: "/Gone"), "/volume1/music/Gone")
        let stalled = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        XCTAssertEqual((NFSSource.listingError(stalled, exportPath: "/volume1/music", relativePath: "/A") as NSError).code, Int(ETIMEDOUT))
    }

    func testLocalFolderListingErrorsBecomeASkippedOrMissingFolder() throws {
        assertDenied(try XCTUnwrap(RemoteLocationUnreadableError.listingFailure(CocoaError(.fileReadNoPermission), path: "/Private")),
                     "/Private")
        let gone = FileManager.default.temporaryDirectory.appendingPathComponent("primuse-gone-\(UUID().uuidString)")
        do {
            _ = try FileManager.default.contentsOfDirectory(at: gone, includingPropertiesForKeys: nil)
            XCTFail("a folder that does not exist cannot be listed")
        } catch {
            assertMissing(try XCTUnwrap(RemoteLocationUnreadableError.listingFailure(error, path: "/Gone")), "/Gone")
        }
        XCTAssertNil(RemoteLocationUnreadableError.listingFailure(URLError(.timedOut), path: "/A"))
        XCTAssertNil(RemoteLocationUnreadableError.listingFailure(SourceError.timeout, path: "/A"))
    }

    /// 本地文件夹的扫描走自己的整树遍历:根下没有读权限的文件夹跳过、系统文件夹不进去,它们下面以前扫进来的歌照旧交回去。
    func testLocalFolderScanSkipsUnreadableAndSystemFoldersAndKeepsTheirSongs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("primuse-local-skip-\(UUID().uuidString)")
        let fm = FileManager.default
        for folder in ["Album", "Private", "#recycle"] {
            try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let audio = Data(repeating: 0x41, count: 64 * 1024)
        try audio.write(to: root.appendingPathComponent("Album/a.mp3"))
        try audio.write(to: root.appendingPathComponent("Private/p.mp3"))
        try audio.write(to: root.appendingPathComponent("#recycle/r.mp3"))
        let locked = root.appendingPathComponent("Private")
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        if (try? fm.contentsOfDirectory(atPath: locked.path)) != nil {
            throw XCTSkip("this process can read a folder without permissions")
        }
        let sourceID = "local-skip-\(UUID().uuidString)"
        let source = LocalFileSource(sourceID: sourceID, basePath: root)
        let keptPrivate = Song(id: "kept-private", title: "P", fileFormat: .mp3, filePath: "/Private/p.mp3", sourceID: sourceID)
        let keptRecycled = Song(id: "kept-recycled", title: "R", fileFormat: .mp3, filePath: "/#recycle/r.mp3", sourceID: sourceID)
        var paths: [String: String] = [:]
        for try await scanned in try await source.scanSongs(from: "/", existingSongs: [keptPrivate, keptRecycled]) {
            paths[scanned.song.id] = scanned.song.filePath
        }
        XCTAssertEqual(Set(paths.values), ["/Album/a.mp3", "/Private/p.mp3", "/#recycle/r.mp3"])
        XCTAssertEqual(paths["kept-private"], "/Private/p.mp3")
        XCTAssertEqual(paths["kept-recycled"], "/#recycle/r.mp3")
    }
}
