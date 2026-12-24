import Foundation
import Testing
@testable import PrimuseKit

@Suite("CUE scan cache")
struct CueSheetScanCacheTests {
    private static let modified = Date(timeIntervalSince1970: 1_760_000_000)

    private static func makeDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("CueSheetScanCacheTests-\(UUID().uuidString)", isDirectory: true)
    }

    private static func version(
        size: Int64 = 12,
        modifiedDate: Date? = modified,
        revision: String? = "\"etag-1\""
    ) -> CueSheetScanCache.FileVersion? {
        CueSheetScanCache.FileVersion(size: size, modifiedDate: modifiedDate, revision: revision)
    }

    @Test("A version needs a modification time or a server revision")
    func versionNeedsChangeSignal() {
        #expect(Self.version(modifiedDate: nil, revision: nil) == nil)
        #expect(Self.version(modifiedDate: nil, revision: "  ") == nil)
        #expect(Self.version(modifiedDate: Date(timeIntervalSince1970: 0), revision: nil) == nil)
        #expect(Self.version(modifiedDate: nil, revision: "abc")?.revision == "abc")
        #expect(Self.version(revision: nil)?.modifiedMilliseconds == 1_760_000_000_000)
    }

    @Test("A sheet is reused only while path and version match")
    func sheetRoundTrip() async {
        let directory = Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CueSheetScanCache(directory: directory)
        let data = Data("FILE \"a.wav\" WAVE".utf8)
        let version = Self.version(size: Int64(data.count))

        await cache.storeSheet(data, path: "/Album/a.cue", version: version, requestedLength: 64 * 1024)

        #expect(await cache.sheet(path: "/Album/a.cue", version: version) == data)
        #expect(await cache.sheet(path: "/Album/b.cue", version: version) == nil)
        #expect(await cache.sheet(path: "/Album/a.cue", version: Self.version(size: Int64(data.count) + 1)) == nil)
        #expect(await cache.sheet(path: "/Album/a.cue", version: Self.version(
            size: Int64(data.count),
            modifiedDate: Self.modified.addingTimeInterval(1)
        )) == nil)
        #expect(await cache.sheet(path: "/Album/a.cue", version: Self.version(
            size: Int64(data.count),
            revision: "\"etag-2\""
        )) == nil)
        #expect(await cache.sheet(path: "/Album/a.cue", version: nil) == nil)
    }

    @Test("Playback reads the last stored sheet whatever its version")
    func latestSheetIgnoresVersion() async {
        let directory = Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CueSheetScanCache(directory: directory)
        let data = Data("FILE \"a.wav\" WAVE".utf8)

        #expect(await cache.latestSheet(path: "/Album/a.cue") == nil)
        await cache.storeSheet(data, path: "/Album/a.cue", version: Self.version(size: Int64(data.count)),
                               requestedLength: 64 * 1024)

        #expect(await cache.latestSheet(path: "/Album/a.cue") == data)
        #expect(await CueSheetScanCache(directory: directory).latestSheet(path: "/Album/a.cue") == data)
        #expect(await cache.latestSheet(path: "/Album/b.cue") == nil)
    }

    @Test("Entries survive a new cache instance on the same directory")
    func persistsAcrossInstances() async {
        let directory = Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = Data(repeating: 0x41, count: 300)
        let version = Self.version(size: 300)

        await CueSheetScanCache(directory: directory)
            .storeSheet(data, path: "/年轻真好/专辑.cue", version: version, requestedLength: 64 * 1024)

        #expect(await CueSheetScanCache(directory: directory)
            .sheet(path: "/年轻真好/专辑.cue", version: version) == data)
    }

    @Test("Short, unsized, unversioned and oversized reads are not stored")
    func incompleteReadsAreNotStored() async {
        let directory = Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CueSheetScanCache(directory: directory)
        let data = Data(repeating: 0x41, count: 100)

        await cache.storeSheet(data, path: "/short.cue", version: Self.version(size: 200), requestedLength: 64 * 1024)
        await cache.storeSheet(data, path: "/unsized.cue", version: Self.version(size: -1), requestedLength: 64 * 1024)
        await cache.storeSheet(data, path: "/plain.cue", version: nil, requestedLength: 64 * 1024)
        let large = Data(repeating: 0x41, count: CueSheetScanCache.maximumSheetBytes + 1)
        await cache.storeSheet(
            large,
            path: "/large.cue",
            version: Self.version(size: Int64(large.count)),
            requestedLength: Int64(large.count)
        )

        #expect(await cache.sheet(path: "/short.cue", version: Self.version(size: 200)) == nil)
        #expect(await cache.sheet(path: "/unsized.cue", version: Self.version(size: -1)) == nil)
        #expect(await cache.sheet(path: "/large.cue", version: Self.version(size: Int64(large.count))) == nil)
    }

    @Test("A read capped by the request length still counts as complete")
    func cappedReadIsComplete() {
        #expect(CueSheetScanCache.isCompleteRead(byteCount: 256, listedSize: 10_000, requestedLength: 256))
        #expect(CueSheetScanCache.isCompleteRead(byteCount: 0, listedSize: 0, requestedLength: 64))
        #expect(!CueSheetScanCache.isCompleteRead(byteCount: 255, listedSize: 10_000, requestedLength: 256))
        #expect(!CueSheetScanCache.isCompleteRead(byteCount: 10, listedSize: -1, requestedLength: 256))
    }

    @Test("WAV DTS verdicts follow the file version and the probe revision")
    func wavVerdicts() async {
        let directory = Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CueSheetScanCache(directory: directory)
        let version = Self.version(size: 50_000_000)

        await cache.storeWAVIsDTS(
            true, path: "/Album/a.wav", version: version,
            prefixByteCount: 256 * 1024, requestedLength: 256 * 1024
        )
        await cache.storeWAVIsDTS(
            false, path: "/Album/short.wav", version: version,
            prefixByteCount: 1024, requestedLength: 256 * 1024
        )

        #expect(await cache.wavIsDTS(path: "/Album/a.wav", version: version) == true)
        #expect(await cache.wavIsDTS(path: "/Album/a.wav", version: Self.version(size: 50_000_001)) == nil)
        #expect(await cache.wavIsDTS(path: "/Album/short.wav", version: version) == nil)
        #expect(await CueSheetScanCache(directory: directory, wavDTSProbeRevision: 2)
            .wavIsDTS(path: "/Album/a.wav", version: version) == nil)
    }

    @Test("Unreadable entries fall back to downloading")
    func corruptEntryIsIgnored() async throws {
        let directory = Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CueSheetScanCache(directory: directory)
        let data = Data("REM".utf8)
        let version = Self.version(size: Int64(data.count))
        await cache.storeSheet(data, path: "/a.cue", version: version, requestedLength: 64 * 1024)

        let sheets = directory.appendingPathComponent("sheets", isDirectory: true)
        for file in try FileManager.default.contentsOfDirectory(at: sheets, includingPropertiesForKeys: nil) {
            try Data("not json".utf8).write(to: file)
        }

        #expect(await cache.sheet(path: "/a.cue", version: version) == nil)
    }

    private actor Replies {
        private var remaining: [Data]
        private(set) var requested: [Int64] = []
        init(_ replies: [Data]) { remaining = replies }
        func next(_ length: Int64) -> Data {
            requested.append(length)
            return remaining.isEmpty ? Data() : remaining.removeFirst()
        }
    }

    @Test("A sheet cut off in transit is read again and never taken for the whole sheet")
    func truncatedSheetsAreReadAgain() async throws {
        func bytes(_ count: Int) -> Data { Data(repeating: 0x41, count: count) }
        func read(_ replies: Replies, listedSize: Int64) async throws -> Data {
            try await CueSheetScanCache.wholeSheet(
                listedSize: listedSize, requestedLength: CueSheetScanCache.requestLength(listedSize: listedSize)
            ) { await replies.next($0) }
        }

        let whole = Replies([bytes(1_000)])
        #expect(try await read(whole, listedSize: 1_000).count == 1_000)
        #expect(await whole.requested == [65_536])

        // 第二次多要一个字节:按区间缓存的读取器不会拿刚才那半份来答。
        let recovered = Replies([bytes(500), bytes(1_000)])
        #expect(try await read(recovered, listedSize: 1_000).count == 1_000)
        #expect(await recovered.requested == [65_536, 65_537])

        let stillShort = Replies([bytes(500), bytes(700)])
        await #expect(throws: CueSheetTruncatedRead(byteCount: 700, expectedByteCount: 1_000)) {
            try await read(stillShort, listedSize: 1_000)
        }
        let empty = Replies([])
        await #expect(throws: CueSheetTruncatedRead(byteCount: 0, expectedByteCount: 1_000)) {
            try await read(empty, listedSize: 1_000)
        }
        #expect(await empty.requested.count == 1)

        // 两次一样长:列表里的大小本来就不准;列表比文件慢一步、大小未知的也照读到的算。
        #expect(try await read(Replies([bytes(500), bytes(500)]), listedSize: 1_000).count == 500)
        #expect(try await read(Replies([bytes(1_200)]), listedSize: 1_000).count == 1_200)
        #expect(try await read(Replies([bytes(300)]), listedSize: -1).count == 300)
    }

    @Test("Only readers that stop at the end of a file are asked past a sheet's listed size")
    func requestsReachPastTheListedSizeWhereThatIsSafe() async throws {
        #expect(CueSheetScanCache.requestLength(listedSize: 1_200) == 65_536)
        #expect(CueSheetScanCache.requestLength(listedSize: -1) == 65_536)
        #expect(CueSheetScanCache.requestLength(listedSize: 65_536) == 66_560)
        #expect(CueSheetScanCache.requestLength(listedSize: 8 << 20) == Int64(CueSheetScanCache.maximumSheetBytes))
        #expect(CueSheetScanCache.requestLength(listedSize: 1_200, readsPastEnd: false) == 1_200)
        #expect(CueSheetScanCache.requestLength(listedSize: -1, readsPastEnd: false) == 65_536)
        #expect(CueSheetScanCache.requestLength(listedSize: 8 << 20, readsPastEnd: false) == Int64(CueSheetScanCache.maximumSheetBytes))
        // 网盘的下载节点遇到超出末尾的区间会拒掉整个请求:断在半路再读一次时也不能多要。
        let replies = Replies([Data(count: 500), Data(count: 1_000)])
        let sheet = try await CueSheetScanCache.wholeSheet(listedSize: 1_000, requestedLength: 1_000) { await replies.next($0) }
        #expect(sheet.count == 1_000)
        #expect(await replies.requested == [1_000, 1_000])
        let clipping = Set(MusicSourceType.allCases.filter(\.clipsReadsPastFileEnd))
        #expect(clipping == [.smb, .nfs, .sftp, .ftp, .webdav, .infiniCloud])
    }

    @Test("A sheet an older version may have cut at the listed size is read again once")
    func sheetsCachedAtTheListedSizeAreCheckedBeforeReuse() async {
        let directory = Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CueSheetScanCache(directory: directory)
        let whole = "FILE \"a.wav\" WAVE\r\n  TRACK 01 AUDIO\r\n    INDEX 01 03:20:00\r\n"
        for (text, isReused) in [(whole, true), (String(whole.dropLast(3)), false), (whole + "  TRACK 02 AU", false)] {
            let data = Data(text.utf8)
            let version = Self.version(size: Int64(data.count))
            await cache.storeSheet(data, path: "/old.cue", version: version, requestedLength: Int64(data.count))
            let reused = await cache.sheet(path: "/old.cue", version: version)
            #expect(reused == (isReused ? data : nil), "\(text.debugDescription)")
            // 列表里的大小准的源照用:下载流量有限的网盘不为核对再下一次。
            #expect(await cache.sheet(path: "/old.cue", version: version, trustsListedSize: true) == data)
            await cache.storeSheet(data, path: "/new.cue", version: version, requestedLength: 64 * 1024)
            #expect(await cache.sheet(path: "/new.cue", version: version) == data)
        }
    }

    @Test("The cache lives under the source's scan directory")
    func directoryLayout() {
        let temporary = URL(fileURLWithPath: "/tmp/root", isDirectory: true)
        let directory = CueSheetScanCache.directory(sourceID: "source-1", temporaryDirectory: temporary)

        #expect(directory.lastPathComponent == "cue")
        #expect(directory.deletingLastPathComponent().lastPathComponent == "primuse_scan_source-1")
        #expect(directory.deletingLastPathComponent().deletingLastPathComponent().path == "/tmp/root")
        // 存储管理按这个前缀统计和清除, 删源时也随之删掉。
        let root = SourceFileCacheLayout.roots.first { $0.name == "primuse_scan_" }
        #expect(root?.location == .temporary)
        #expect(root.flatMap {
            SourceFileCacheLayout.sourceID(entryName: "primuse_scan_source-1", root: $0)
        } == "source-1")
    }
}
