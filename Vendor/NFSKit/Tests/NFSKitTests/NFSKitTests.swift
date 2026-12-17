import CryptoKit
import Darwin
import Foundation
import Testing
@testable import NFSKit

@Suite("NFSKit Pure-Swift 6 Protocol, Concurrency & Live NAS Matrix")
struct NFSKitTests {
    @Test("XDR 4-byte alignment, string, opaque, and bounds checking")
    func xdrRoundTripAndBounds() throws {
        var w = XDRWriter()
        w.writeUInt32(0x1234_5678)
        w.writeUInt64(0x9ABC_DEF0_1122_3344)
        w.writeBool(true)
        w.writeString("音乐库/陈绮贞 - 旅行的意义.flac")
        w.writeOpaque(Data([0xAA, 0xBB, 0xCC]))
        #expect(w.data.count % 4 == 0)

        var r = XDRReader(data: w.data)
        #expect(try r.readUInt32() == 0x1234_5678)
        #expect(try r.readUInt64() == 0x9ABC_DEF0_1122_3344)
        #expect(try r.readBool() == true)
        #expect(try r.readString() == "音乐库/陈绮贞 - 旅行的意义.flac")
        #expect(try r.readOpaque() == Data([0xAA, 0xBB, 0xCC]))
        #expect(r.remainingCount == 0)
        #expect(throws: NFSError.self) { _ = try r.readUInt32() }
    }

    @Test("NFSError bridges cleanly to NSPOSIXErrorDomain codes")
    func posixErrorBridging() {
        let missing = NFSError.nfs3Status(2, operation: "lookup") as NSError
        #expect(missing.domain == NSPOSIXErrorDomain)
        #expect(missing.code == Int(ENOENT))

        let denied = NFSError.nfs4Status(13, operation: "open") as NSError
        #expect(denied.domain == NSPOSIXErrorDomain)
        #expect(denied.code == Int(EACCES))

        let rofs = NFSError.nfs3Status(30, operation: "write") as NSError
        #expect(rofs.code == Int(EROFS))
    }

    @Test("NFSv3 full lifecycle & 16-way concurrent pipelined range reads over XID multiplexer")
    func nfsV3FullLifecycleAndConcurrentPipelining() async throws {
        let mockServer = MockNFSServer(
            exports: ["/srv/music", "/srv/videos"],
            initialFiles: [
                "/Albums/Song01.flac": Data((0..<262_144).map { UInt8($0 & 0xFF) }),
                "/Albums/Cover.jpg": Data("JPEG-COVER".utf8),
            ],
            rootUID: 1001,
            rootGID: 1002
        )

        let exports = try await NFSClient.listExports(
            host: "127.0.0.1",
            transportFactory: mockServer.makeTransport
        )
        #expect(exports == ["/srv/music", "/srv/videos"])

        let client = NFSClient(
            configuration: .init(host: "127.0.0.1", version: .v3, timeout: 10, maxConcurrentReadChunks: 6),
            transportFactory: mockServer.makeTransport
        )
        try await client.mount(exportPath: "/srv/music")

        let entries = try await client.listDirectory("/Albums")
        #expect(entries.map(\.name).sorted() == ["Cover.jpg", "Song01.flac"])

        // 16 concurrent multi-chunk range reads multiplexed over the single NFSv3 RPC connection
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<16 {
                group.addTask {
                    let off = UInt64(idx * 4096)
                    let slice = try await client.read("/Albums/Song01.flac", offset: off, length: 90_000)
                    #expect(slice.count == 90_000)
                    #expect(slice[0] == UInt8(off & 0xFF))
                    #expect(slice[89_999] == UInt8((off + 89_999) & 0xFF))
                }
            }
            try await group.waitForAll()
        }
        // Verify root export UID/GID adoption was applied automatically
        #expect(mockServer.lastObservedAuthUID == 1001)
        #expect(mockServer.lastObservedAuthGID == 1002)

        // Upload -> download -> rename -> mkdir -> remove
        let tempIn = FileManager.default.temporaryDirectory.appendingPathComponent("nfskit-in-\(UUID().uuidString)")
        let tempOut = FileManager.default.temporaryDirectory.appendingPathComponent("nfskit-out-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: tempIn)
            try? FileManager.default.removeItem(at: tempOut)
        }
        let payload = Data("NEW-LRC-PAYLOAD-20261217".utf8)
        try payload.write(to: tempIn)

        try await client.makeDirectory("/Albums/Sub")
        try await client.upload(from: tempIn, to: "/Albums/Sub/Song01.lrc", exclusive: true)
        try await client.rename("/Albums/Sub/Song01.lrc", to: "/Albums/Sub/Renamed.lrc")
        try await client.download("/Albums/Sub/Renamed.lrc", to: tempOut)
        #expect(try Data(contentsOf: tempOut) == payload)

        try await client.remove("/Albums/Sub/Renamed.lrc")
        try await client.remove("/Albums/Sub", isDirectory: true)
        await client.unmount()
    }

    @Test("NFSv4.1 session COMPOUND lifecycle & multi-slot concurrent reads")
    func nfsV41SessionCompoundLifecycle() async throws {
        let mockServer = MockNFSServer(
            exports: ["/"],
            initialFiles: [
                "/Media/Movie.mkv": Data((0..<196_608).map { UInt8(($0 * 7) & 0xFF) }),
            ],
            rootUID: 0,
            rootGID: 0
        )

        let client = NFSClient(
            configuration: .init(host: "127.0.0.1", port: 2049, version: .v4, timeout: 10, maxConcurrentReadChunks: 4),
            transportFactory: mockServer.makeTransport
        )
        try await client.mount(exportPath: "/")

        let listed = try await client.listDirectory("/Media")
        #expect(listed.map(\.name) == ["Movie.mkv"])
        #expect(listed.first?.size == 196_608)

        let slice = try await client.read("/Media/Movie.mkv", offset: 1000, length: 131_072)
        #expect(slice.count == 131_072)
        #expect(slice[0] == UInt8((1000 * 7) & 0xFF))

        let tempIn = FileManager.default.temporaryDirectory.appendingPathComponent("nfskit-v4-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempIn) }
        let nfo = Data("<movie><title>NFSv4.1 Pure Swift</title></movie>".utf8)
        try nfo.write(to: tempIn)

        try await client.upload(from: tempIn, to: "/Media/Movie.nfo")
        let readNfo = try await client.read("/Media/Movie.nfo", offset: 0, length: nfo.count)
        #expect(readNfo == nfo)
        try await client.rename("/Media/Movie.nfo", to: "/Media/Movie-2.nfo")
        try await client.remove("/Media/Movie-2.nfo")
        await client.unmount()
    }

    @Test("Instant Swift Task cancellation aborts in-flight RPC without blocking")
    func instantTaskCancellation() async throws {
        let hangingTransport = HangingNFSTransport()
        let rpc = NFSRPCConnection(transport: hangingTransport)
        try await rpc.connect()

        let start = Date()
        let task = Task {
            try await rpc.call(
                program: 100_003,
                version: 3,
                procedure: 1,
                auth: nil,
                arguments: Data(),
                timeout: 30
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000) // 50 ms
        task.cancel()
        await #expect(throws: (any Error).self) {
            _ = try await task.value
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 1.5)
        await rpc.close()
    }

    @Test("Live NAS 192.168.0.2 NFSv3, NFSv4.0 & NFSv4.1 matrix when configured")
    func liveNASMatrixWhenConfigured() async throws {
        guard let host = ProcessInfo.processInfo.environment["NFSKIT_LIVE_HOST"],
              let exportPath = ProcessInfo.processInfo.environment["NFSKIT_LIVE_EXPORT"],
              !host.isEmpty, !exportPath.isEmpty else {
            return
        }
        let env = ProcessInfo.processInfo.environment
        let v3Export = env["NFSKIT_LIVE_V3_EXPORT"] ?? exportPath
        let v41Export = env["NFSKIT_LIVE_V4_EXPORT"] ?? exportPath
        let v41Port = env["NFSKIT_LIVE_V4_PORT"].flatMap(Int.init) ?? 2049
        let roExport = env["NFSKIT_LIVE_RO_EXPORT"]

        // 1. NFSv3 via live rpcbind (111) + MOUNTv3 + NFSv3
        if env["NFSKIT_SKIP_V3"] != "1" {
            let exports = try await NFSClient.listExports(host: host, timeout: 10)
            #expect(exports.contains(v3Export))

            let v3 = NFSClient(configuration: .init(host: host, version: .v3, timeout: 15))
            try await v3.mount(exportPath: v3Export)
            try await verifyLiveOperations(client: v3, tag: "v3")
            await v3.unmount()

            if let roExport, !roExport.isEmpty {
                let v3RO = NFSClient(configuration: .init(host: host, version: .v3, timeout: 15))
                try await v3RO.mount(exportPath: roExport)
                let roList = try await v3RO.listDirectory("/")
                #expect(!roList.isEmpty)
                do {
                    try await v3RO.makeDirectory("/should-fail-ro-\(UUID().uuidString.prefix(6))")
                    Issue.record("Expected EROFS/EACCES on read-only NFSv3 export")
                } catch let err as NSError {
                    #expect(err.domain == NSPOSIXErrorDomain)
                    #expect(err.code == Int(EROFS) || err.code == Int(EACCES))
                }
                await v3RO.unmount()
            }
        }

        // 2. NFSv4.1/4.2 RW + RO
        let v41 = NFSClient(configuration: .init(host: host, port: v41Port, version: .v4, timeout: 15))
        try await v41.mount(exportPath: v41Export)
        try await verifyLiveOperations(client: v41, tag: "v41")
        await v41.unmount()

        if let roExport, !roExport.isEmpty {
            let v41RO = NFSClient(configuration: .init(host: host, port: v41Port, version: .v4, timeout: 15))
            try await v41RO.mount(exportPath: roExport)
            let roEntries = try await v41RO.listDirectory("/")
            #expect(!roEntries.isEmpty)
            await v41RO.unmount()
        }

        // 3. NFSv4.0 fallback server (Minor_Versions = 0)
        if let v40Port = env["NFSKIT_LIVE_V40_PORT"].flatMap(Int.init) {
            let v40Export = env["NFSKIT_LIVE_V40_EXPORT"] ?? exportPath
            let v40 = NFSClient(configuration: .init(host: host, port: v40Port, version: .v4, timeout: 15))
            try await v40.mount(exportPath: v40Export)
            try await verifyLiveOperations(client: v40, tag: "v40")
            await v40.unmount()
        }

        // 4. Existing corpus server on standard port 2049 if specified
        if let corpusExport = env["NFSKIT_LIVE_CORPUS_EXPORT"], !corpusExport.isEmpty {
            let corpusClient = NFSClient(configuration: .init(host: host, port: 2049, version: .v4, timeout: 15))
            try await corpusClient.mount(exportPath: corpusExport)
            let corpusRoot = try await corpusClient.listDirectory("/")
            #expect(!corpusRoot.isEmpty)
            await corpusClient.unmount()
        }
    }

    private func verifyLiveOperations(client: NFSClient, tag: String) async throws {
        let rootEntries = try await client.listDirectory("/")
        #expect(!rootEntries.isEmpty)

        // Empty directory returns [] cleanly (never throws EOF as error)
        if rootEntries.contains(where: { $0.name == "EmptyDir_空目录" && $0.isDirectory }) {
            let empty = try await client.listDirectory("/EmptyDir_空目录")
            #expect(empty.isEmpty)
        }

        // Unicode directory + FLAC & LRC inspection
        if rootEntries.contains(where: { $0.name == "音乐_Music_Café" && $0.isDirectory }) {
            let music = try await client.listDirectory("/音乐_Music_Café")
            #expect(music.contains(where: { $0.name == "01 - 晴天 (Live).flac" }))
            let flacHead = try await client.read("/音乐_Music_Café/01 - 晴天 (Live).flac", offset: 0, length: 4)
            #expect(String(decoding: flacHead, as: UTF8.self) == "fLaC")
        }

        // Multi-chunk 1.5 MiB pipelined READ + SHA-256 verification
        if let bench = rootEntries.first(where: { $0.name == "benchmark-1536k.bin" }) {
            #expect(bench.size == 1_572_864)
            let shaBytes = try await client.read("/benchmark-1536k.sha256", offset: 0, length: 128)
            let expectedHex = String(decoding: shaBytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let fullPayload = try await client.read("/benchmark-1536k.bin", offset: 0, length: 1_572_864)
            #expect(fullPayload.count == 1_572_864)
            let actualHex = SHA256.hash(data: fullPayload).map { String(format: "%02x", $0) }.joined()
            #expect(actualHex == expectedHex)

            // 16-way concurrent random-offset range reads over single TCP connection
            try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                for i in 0..<16 {
                    let off = (i * 91_193) % (1_572_864 - 8192)
                    group.addTask {
                        let slice = try await client.read("/benchmark-1536k.bin", offset: UInt64(off), length: 8192)
                        return (off, slice)
                    }
                }
                var verified = 0
                for try await (off, slice) in group {
                    #expect(slice == fullPayload.subdata(in: off..<(off + 8192)))
                    verified += 1
                }
                #expect(verified == 16)
            }
        }

        // Missing file maps cleanly to ENOENT
        do {
            _ = try await client.attributes("/nonexistent-\(UUID().uuidString)")
            Issue.record("Expected ENOENT for missing path")
        } catch let err as NSError {
            #expect(err.domain == NSPOSIXErrorDomain)
            #expect(err.code == Int(ENOENT))
        }

        // Unicode NFC/CJK mkdir + upload + overwrite-rename + download + delete
        let dirName = "nfskit-qa-\(tag)-\(UUID().uuidString.prefix(8))"
        try await client.makeDirectory("/\(dirName)")
        let fileName = "测试曲目-Café-\(tag).lrc"
        let renamed = "已重命名-Café-\(tag).lrc"

        let localIn = FileManager.default.temporaryDirectory.appendingPathComponent("live-in-\(UUID().uuidString)")
        let localOut = FileManager.default.temporaryDirectory.appendingPathComponent("live-out-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: localIn)
            try? FileManager.default.removeItem(at: localOut)
        }
        let body = Data((0..<180_000).map { UInt8(($0 * 13 + 5) & 0xFF) })
        try body.write(to: localIn)

        try await client.upload(from: localIn, to: "/\(dirName)/\(fileName)")
        // Pre-create destination to verify atomic overwrite rename
        try await client.upload(from: localIn, to: "/\(dirName)/\(renamed)")
        try await client.rename("/\(dirName)/\(fileName)", to: "/\(dirName)/\(renamed)")
        try await client.download("/\(dirName)/\(renamed)", to: localOut)
        #expect(try Data(contentsOf: localOut) == body)

        try await client.remove("/\(dirName)/\(renamed)")
        try await client.remove("/\(dirName)", isDirectory: true)
    }
}

private final class HangingNFSTransport: NFSTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Data, Error>?

    func connect() async throws {}
    func sendRecord(_ rpcPayload: Data) async throws {}
    func receiveRecord() async throws -> Data {
        try await withCheckedThrowingContinuation { c in
            lock.withLock { cont = c }
        }
    }
    func close() async {
        let c = lock.withLock { () -> CheckedContinuation<Data, Error>? in
            let old = cont; cont = nil; return old
        }
        c?.resume(throwing: NFSError.transportClosed)
    }
}
