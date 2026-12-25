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
        w.writeString("音乐库/陈试声 - 纸船的旅程.flac")
        w.writeOpaque(Data([0xAA, 0xBB, 0xCC]))
        #expect(w.data.count % 4 == 0)

        var r = XDRReader(data: w.data)
        #expect(try r.readUInt32() == 0x1234_5678)
        #expect(try r.readUInt64() == 0x9ABC_DEF0_1122_3344)
        #expect(try r.readBool() == true)
        #expect(try r.readString() == "音乐库/陈试声 - 纸船的旅程.flac")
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

        let wrongSec = NFSError.nfs4Status(10016, operation: "lookup") as NSError
        #expect(wrongSec.code == Int(EACCES))
    }

    @Test("RFC 3961/3962 AES-CTS-HMAC-SHA1-96 vectors & RFC 4121 GSS MIC/Wrap (including RRC rotation)")
    func kerberosRFCVectorsAndGSSTokens() throws {
        // 1. RFC 3961 Appendix A.2: 128-fold("kerberos") = "kerberos" (6b65726265726f73) || rot13("kerberos") (7b9b5b2b93132b93)
        let folded = KerberosCrypto.nfold128(Data("kerberos".utf8))
        let foldedHex = folded.map { String(format: "%02x", $0) }.joined()
        #expect(foldedHex == "6b65726265726f737b9b5b2b93132b93")

        // 2. RFC 3962 Appendix B Sample Test Vectors (iteration_count = 1)
        let salt = Data("ATHENA.MIT.EDUraeburn".utf8)
        let k128 = try KerberosCrypto.stringToKey(password: "password", salt: salt, iterations: 1, etype: .aes128CTS)
        let k256 = try KerberosCrypto.stringToKey(password: "password", salt: salt, iterations: 1, etype: .aes256CTS)
        #expect(k128.keyData.map { String(format: "%02x", $0) }.joined() == "42263c6e89f4fc28b8df68ee09799f15")
        #expect(k256.keyData.map { String(format: "%02x", $0) }.joined() == "fe697b52bc0d3ce14432ba036a92e65bbb52280990a2fa27883998d72af30161")

        // 3. AES-CTS-HMAC-SHA1-96 roundtrips across 0, 1, 15, 16, 17, 31, 32, and 4099 byte payloads
        for len in [0, 1, 15, 16, 17, 31, 32, 4099] {
            let msg = Data((0..<len).map { UInt8(($0 * 17 + 3) & 0xFF) })
            let enc = try KerberosCrypto.encrypt(key: k256, usage: 11, plaintext: msg)
            let dec = try KerberosCrypto.decrypt(key: k256, usage: 11, ciphertext: enc)
            #expect(dec == msg)
        }

        // 4. RFC 4121 GSS GetMIC / VerifyMIC (Initiator & Acceptor)
        let rpcHdr = Data("ONC-RPC-CALL-HEADER-BYTES".utf8)
        let initMIC = try KerberosCrypto.makeMICToken(key: k256, sentByAcceptor: false, acceptorSubkey: true, sequenceNumber: 42, message: rpcHdr)
        try KerberosCrypto.verifyMICToken(key: k256, expectFromAcceptor: false, acceptorSubkey: true, message: rpcHdr, micToken: initMIC)

        let accMIC = try KerberosCrypto.makeMICToken(key: k256, sentByAcceptor: true, acceptorSubkey: true, sequenceNumber: 99, message: rpcHdr)
        try KerberosCrypto.verifyMICToken(key: k256, expectFromAcceptor: true, acceptorSubkey: true, message: rpcHdr, micToken: accMIC)

        // 5. RFC 4121 GSS Wrap / Unwrap including simulated MIT libgssapi_krb5 / libntirpc gss_wrap_iov RRC=28 right-rotation!
        let secretBody = Data((0..<517).map { UInt8(($0 * 9 + 1) & 0xFF) })
        let accWrapped = try KerberosCrypto.wrapConfidential(
            key: k256,
            sentByAcceptor: true,
            acceptorSubkey: true,
            sequenceNumber: 100,
            plaintext: secretBody
        )
        #expect(try KerberosCrypto.unwrapConfidential(key: k256, expectFromAcceptor: true, acceptorSubkey: true, wrapToken: accWrapped) == secretBody)

        // Rotate body right by RRC = 28 bytes and update header[6..7] = 28 to verify RRC unrotation
        let rrc = 28
        var rotatedTok = accWrapped.prefix(16)
        rotatedTok[rotatedTok.startIndex + 6] = 0
        rotatedTok[rotatedTok.startIndex + 7] = UInt8(rrc)
        let origBody = accWrapped.dropFirst(16)
        let tail = origBody.suffix(rrc)
        let head = origBody.prefix(origBody.count - rrc)
        rotatedTok.append(tail)
        rotatedTok.append(head)
        let unwrappedRotated = try KerberosCrypto.unwrapConfidential(
            key: k256,
            expectFromAcceptor: true,
            acceptorSubkey: true,
            wrapToken: rotatedTok
        )
        #expect(unwrappedRotated == secretBody)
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

    @Test("NFSv3 & NFSv4 short reads, short writes, and truncated non-EOF downloads preserve integrity")
    func nfsShortReadsShortWritesAndTruncatedDownloadIntegrity() async throws {
        let content = Data((0..<120_000).map { UInt8(($0 * 29 + 11) & 0xFF) })
        let uploadPayload = Data((0..<110_000).map { UInt8(($0 * 13 + 5) & 0xFF) })
        let tempIn = FileManager.default.temporaryDirectory
            .appendingPathComponent("nfskit-short-in-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempIn) }
        try uploadPayload.write(to: tempIn)

        for version in [NFSProtocolVersion.v3, .v4] {
            let shortServer = MockNFSServer(
                exports: ["/"],
                initialFiles: ["/Albums/Track.flac": content],
                rootUID: 0,
                rootGID: 0,
                maxReadReplyBytes: 4_097,
                maxWriteAcceptBytes: 5_555
            )
            let client = NFSClient(
                configuration: .init(
                    host: "127.0.0.1",
                    port: 2049,
                    version: version,
                    timeout: 10,
                    maxConcurrentReadChunks: 4
                ),
                transportFactory: shortServer.makeTransport
            )
            try await client.mount(exportPath: "/")

            // Single-chunk short read (<= rtmax) loops to full length
            let single = try await client.read("/Albums/Track.flac", offset: 1234, length: 12_000)
            #expect(single == content[1234..<13_234])

            // Multi-chunk pipelined short read loops every chunk without truncating
            let full = try await client.read("/Albums/Track.flac", offset: 0, length: content.count)
            #expect(full == content)

            // Short write upload loops every chunk without dropping tail bytes
            try await client.upload(from: tempIn, to: "/Albums/Uploaded.flac")
            let roundTripped = try await client.read("/Albums/Uploaded.flac", offset: 0, length: uploadPayload.count)
            #expect(roundTripped == uploadPayload)
            await client.unmount()

            // Zero-byte non-EOF read during download throws and never promotes truncated .part file
            let truncServer = MockNFSServer(
                exports: ["/"],
                initialFiles: ["/Albums/Track.flac": content],
                rootUID: 0,
                rootGID: 0,
                maxReadReplyBytes: 16_384,
                zeroByteNonEOFReadAtOffset: 32_768
            )
            let truncClient = NFSClient(
                configuration: .init(host: "127.0.0.1", port: 2049, version: version, timeout: 10),
                transportFactory: truncServer.makeTransport
            )
            try await truncClient.mount(exportPath: "/")
            let dlDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("nfskit-dl-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dlDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dlDir) }
            let dest = dlDir.appendingPathComponent("Track.flac")

            await #expect(throws: NFSError.self) {
                try await truncClient.download("/Albums/Track.flac", to: dest)
            }
            #expect(!FileManager.default.fileExists(atPath: dest.path))
            #expect(try FileManager.default.contentsOfDirectory(atPath: dlDir.path).isEmpty)
            await truncClient.unmount()
        }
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

        // 5. Enterprise Kerberos RPCSEC_GSS Matrix (sec=krb5, sec=krb5i, sec=krb5p, and .auto across NFSv3 & NFSv4.1)
        if let krbPrincipal = env["NFSKIT_LIVE_KRB_PRINCIPAL"], !krbPrincipal.isEmpty,
           let krbPass = env["NFSKIT_LIVE_KRB_PASS"], !krbPass.isEmpty {
            let krbHost = env["NFSKIT_LIVE_KRB_NFS_HOST"] ?? host
            let krbPort = env["NFSKIT_LIVE_KRB_NFS_PORT"].flatMap(Int.init) ?? 2049
            let krbMountPort = env["NFSKIT_LIVE_KRB_MOUNT_PORT"].flatMap(Int.init)
            let krbExport = env["NFSKIT_LIVE_KRB_EXPORT"] ?? exportPath
            let krbV3Export = env["NFSKIT_LIVE_KRB_V3_EXPORT"] ?? krbExport
            let krbRealm = env["NFSKIT_LIVE_KRB_REALM"]
            let kdcHost = env["NFSKIT_LIVE_KRB_KDC_HOST"] ?? krbHost
            let kdcPort = env["NFSKIT_LIVE_KRB_KDC_PORT"].flatMap(UInt16.init) ?? 88
            let svcHost = env["NFSKIT_LIVE_KRB_SVC_HOST"] ?? krbHost

            // 5a. Wrong Kerberos password MUST fail cleanly with EACCES
            let badKrbClient = NFSClient(configuration: .init(
                host: krbHost,
                port: krbPort,
                mountPort: krbMountPort,
                version: .v4,
                timeout: 15,
                kerberos: .init(
                    principal: krbPrincipal,
                    password: krbPass + "-wrong",
                    realm: krbRealm,
                    kdcHost: kdcHost,
                    kdcPort: kdcPort,
                    serviceHost: svcHost,
                    security: .krb5
                )
            ))
            do {
                try await badKrbClient.mount(exportPath: krbExport)
                Issue.record("Expected wrong Kerberos password to fail with EACCES")
            } catch let err as NSError {
                #expect(err.domain == NSPOSIXErrorDomain)
                #expect(err.code == Int(EACCES))
            }

            // 5b. Unauthenticated AUTH_SYS against strict Kerberos export MUST be rejected
            let unauthV4 = NFSClient(configuration: .init(host: krbHost, port: krbPort, version: .v4, timeout: 15))
            do {
                try await unauthV4.mount(exportPath: krbExport)
                Issue.record("Expected unauthenticated AUTH_SYS mount on Kerberos-only export to fail")
            } catch {
                // Expected WRONGSEC / EACCES
            }

            // 5c. Full matrix: [.krb5, .krb5i, .krb5p, .auto] across BOTH NFSv3 (if mountPort present) and NFSv4.1!
            for sec in [NFSKerberosSecurity.krb5, .krb5i, .krb5p, .auto] {
                let creds = NFSKerberosCredentials(
                    principal: krbPrincipal,
                    password: krbPass,
                    realm: krbRealm,
                    kdcHost: kdcHost,
                    kdcPort: kdcPort,
                    serviceHost: svcHost,
                    security: sec
                )

                if let krbMountPort {
                    let v3Krb = NFSClient(configuration: .init(
                        host: krbHost,
                        port: krbPort,
                        mountPort: krbMountPort,
                        version: .v3,
                        timeout: 20,
                        kerberos: creds
                    ))
                    try await v3Krb.mount(exportPath: krbV3Export)
                    let activeSec = await v3Krb.negotiatedKerberosSecurity
                    if sec != .auto {
                        #expect(activeSec == sec)
                    } else {
                        #expect(activeSec != nil)
                    }
                    try await verifyLiveOperations(client: v3Krb, tag: "v3-\(sec.rawValue)")
                    await v3Krb.unmount()
                }

                let v4Krb = NFSClient(configuration: .init(
                    host: krbHost,
                    port: krbPort,
                    version: .v4,
                    timeout: 20,
                    kerberos: creds
                ))
                try await v4Krb.mount(exportPath: krbExport)
                let activeV4Sec = await v4Krb.negotiatedKerberosSecurity
                if sec != .auto {
                    #expect(activeV4Sec == sec)
                } else {
                    #expect(activeV4Sec != nil)
                }
                try await verifyLiveOperations(client: v4Krb, tag: "v41-\(sec.rawValue)")
                await v4Krb.unmount()
            }

            // 5d. Strict krb5p-only export: .auto MUST negotiate .krb5p via MOUNT auth_flavors (v3) & OP_SECINFO (v4)!
            if let pOnlyV4 = env["NFSKIT_LIVE_KRB_PONLY_EXPORT"], !pOnlyV4.isEmpty {
                let autoCreds = NFSKerberosCredentials(
                    principal: krbPrincipal,
                    password: krbPass,
                    realm: krbRealm,
                    kdcHost: kdcHost,
                    kdcPort: kdcPort,
                    serviceHost: svcHost,
                    security: .auto
                )
                if let krbMountPort, let pOnlyV3 = env["NFSKIT_LIVE_KRB_PONLY_V3_EXPORT"] {
                    let v3Auto = NFSClient(configuration: .init(
                        host: krbHost,
                        port: krbPort,
                        mountPort: krbMountPort,
                        version: .v3,
                        timeout: 20,
                        kerberos: autoCreds
                    ))
                    try await v3Auto.mount(exportPath: pOnlyV3)
                    #expect(await v3Auto.negotiatedKerberosSecurity == .krb5p)
                    let items = try await v3Auto.listDirectory("/")
                    #expect(!items.isEmpty)
                    await v3Auto.unmount()
                }

                let v4Auto = NFSClient(configuration: .init(
                    host: krbHost,
                    port: krbPort,
                    version: .v4,
                    timeout: 20,
                    kerberos: autoCreds
                ))
                try await v4Auto.mount(exportPath: pOnlyV4)
                #expect(await v4Auto.negotiatedKerberosSecurity == .krb5p)
                let v4Items = try await v4Auto.listDirectory("/")
                #expect(!v4Items.isEmpty)
                await v4Auto.unmount()
            }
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
