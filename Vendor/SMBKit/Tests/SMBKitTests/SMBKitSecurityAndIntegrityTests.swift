import CryptoKit
import Foundation
import Testing
@testable import SMBKit

@Suite("SMBKit Signing, Encryption & Short Read/Write Integrity")
struct SMBKitSecurityAndIntegrityTests {

    @Test("An anonymous session and the account named guest use distinct identities")
    func anonymousSessionIdentity() throws {
        var challenge = Data("NTLMSSP\0".utf8)
        challenge.append(contentsOf: [2, 0, 0, 0])
        challenge.append(Data(count: 8))
        challenge.append(contentsOf: [1, 2, 8, 2])
        challenge.append(Data(count: 32))
        func message(_ credential: SMBCredential) throws -> [UInt8] {
            let result = try NTLMAuthenticator.makeAuthenticateToken(
                challengeSecurityBuffer: challenge,
                type1Message: NTLMAuthenticator.makeNegotiateToken().ntlmType1,
                credential: credential
            )
            let start = try #require(result.spnegoToken.range(of: Data("NTLMSSP\0".utf8)))
            let bytes = Array(result.spnegoToken[start.lowerBound...])
            try #require(bytes.count >= 65)
            return bytes
        }
        let anonymous = try message(.guest)
        #expect(anonymous[61] & 8 == 8)
        #expect(Array(anonymous[12..<16]) == [1, 0, 1, 0])
        #expect(anonymous.last == 0)
        #expect(anonymous[20..<60].allSatisfy { $0 == 0 })
        let named = try message(.init(username: "guest", password: ""))
        #expect(named[61] & 8 == 0)
        #expect(named[36] == 10)
        #expect(named[20] != 0)
    }

    @Test("Explicit guest mode respects mandatory server signing and encryption")
    func guestRespectsServerProtection() async throws {
        let settings: [(UInt16, UInt16)] = [(3, 1), (1, 5)]
        for (mode, flags) in settings {
            let server = MockSMBWireServer(dialect: .v3_1_1, serverSecurityMode: mode,
                                           negotiatedCipher: .aes128GCM, sessionFlags: flags)
            let conn = SMBConnection(configuration: SMBClientConfiguration(host: "test.invalid", credential: .guest),
                                     transport: server.makeTransport())
            await #expect(throws: SMBError.self) {
                _ = try await conn.connectAndAuthenticate()
            }
            await conn.close()
        }
    }

    // MARK: - PV-01: Signing & Encryption Enforcement

    @Test("Rejects unsigned response when signing is required (no SMB2_FLAGS_SIGNED strip bypass)")
    func rejectsUnsignedResponseWhenSigningRequired() async throws {
        let server = MockSMBWireServer(
            dialect: .v2_1,
            serverSecurityMode: 0x0003,
            signSessionSetupResponse: true,
            signPostHandshakeResponses: false // attacker strips SMB2_FLAGS_SIGNED on ECHO
        )
        let conn = SMBConnection(
            configuration: SMBClientConfiguration(
                host: "127.0.0.1",
                credential: .init(username: "alice", password: "secret"),
                authentication: .ntlmv2Only,
                requireSigning: true
            ),
            transport: server.makeTransport()
        )
        _ = try await conn.connectAndAuthenticate()
        do {
            try await conn.echo()
            Issue.record("Expected unsigned ECHO response to be rejected")
        } catch let err as SMBError {
            guard case .signatureVerificationFailed = err else {
                Issue.record("Expected signatureVerificationFailed, got \(err)")
                return
            }
        }
        await conn.close()
    }

    @Test("Rejects unsigned final SESSION_SETUP response when signing is required")
    func rejectsUnsignedSessionSetupWhenSigningRequired() async throws {
        let server = MockSMBWireServer(
            dialect: .v2_1,
            serverSecurityMode: 0x0003,
            signSessionSetupResponse: false
        )
        let conn = SMBConnection(
            configuration: SMBClientConfiguration(
                host: "127.0.0.1",
                credential: .init(username: "alice", password: "secret"),
                authentication: .ntlmv2Only,
                requireSigning: true
            ),
            transport: server.makeTransport()
        )
        do {
            _ = try await conn.connectAndAuthenticate()
            Issue.record("Expected unsigned SESSION_SETUP response to fail")
        } catch let err as SMBError {
            guard case .signatureVerificationFailed = err else {
                Issue.record("Expected signatureVerificationFailed, got \(err)")
                return
            }
        }
    }

    @Test("Rejects server Guest/Null sessionFlags downgrade when signing or encryption is required")
    func rejectsGuestFlagDowngrade() async throws {
        for (reqSign, reqEnc, forcedFlags) in [
            (true, false, UInt16(0x0001)),
            (true, false, UInt16(0x0002)),
            (false, true, UInt16(0x0001)),
        ] {
            let server = MockSMBWireServer(
                dialect: .v3_1_1,
                negotiatedCipher: .aes128GCM,
                sessionFlags: forcedFlags
            )
            let conn = SMBConnection(
                configuration: SMBClientConfiguration(
                    host: "127.0.0.1",
                    credential: .init(username: "alice", password: "secret"),
                    authentication: .ntlmv2Only,
                    requireSigning: reqSign,
                    requireEncryption: reqEnc
                ),
                transport: server.makeTransport()
            )
            await #expect(throws: SMBError.self) {
                _ = try await conn.connectAndAuthenticate()
            }
        }
    }

    @Test("Refuses silent plaintext downgrade when requireEncryption is set without a negotiated cipher")
    func refusesPlaintextDowngradeWhenCipherMissing() async throws {
        // Case 1: SMB 2.1 (encryption not supported)
        let server21 = MockSMBWireServer(dialect: .v2_1, negotiatedCipher: nil)
        let conn21 = SMBConnection(
            configuration: SMBClientConfiguration(
                host: "127.0.0.1",
                credential: .init(username: "alice", password: "secret"),
                authentication: .ntlmv2Only,
                requireEncryption: true
            ),
            transport: server21.makeTransport()
        )
        await #expect(throws: SMBError.self) {
            _ = try await conn21.connectAndAuthenticate()
        }

        // Case 2: SMB 3.1.1 server omits encryption cipher context
        let server311 = MockSMBWireServer(dialect: .v3_1_1, negotiatedCipher: nil)
        let conn311 = SMBConnection(
            configuration: SMBClientConfiguration(
                host: "127.0.0.1",
                credential: .init(username: "alice", password: "secret"),
                authentication: .ntlmv2Only,
                requireEncryption: true
            ),
            transport: server311.makeTransport()
        )
        await #expect(throws: SMBError.self) {
            _ = try await conn311.connectAndAuthenticate()
        }
    }

    @Test("Accepts properly signed SMB 2.1 and encrypted SMB 3.1.1 sessions, and rejects plaintext reply on encrypted session/share")
    func enforcesEncryptedSessionAndEncryptedShareResponses() async throws {
        // 1. Valid signed SMB 2.1 works
        let signedServer = MockSMBWireServer(
            dialect: .v2_1,
            serverSecurityMode: 0x0003,
            signSessionSetupResponse: true,
            signPostHandshakeResponses: true
        )
        let signedConn = SMBConnection(
            configuration: SMBClientConfiguration(
                host: "127.0.0.1",
                credential: .init(username: "alice", password: "secret"),
                authentication: .ntlmv2Only,
                requireSigning: true
            ),
            transport: signedServer.makeTransport()
        )
        let signedInfo = try await signedConn.connectAndAuthenticate()
        #expect(signedInfo.isSigningRequired)
        try await signedConn.echo()
        await signedConn.close()

        // 2. Valid encrypted SMB 3.1.1 works
        let encServer = MockSMBWireServer(
            dialect: .v3_1_1,
            negotiatedCipher: .aes128GCM,
            sessionFlags: 0x0004,
            signSessionSetupResponse: true,
            encryptPostHandshakeResponses: true
        )
        let encConn = SMBConnection(
            configuration: SMBClientConfiguration(
                host: "127.0.0.1",
                credential: .init(username: "alice", password: "secret"),
                authentication: .ntlmv2Only,
                requireEncryption: true
            ),
            transport: encServer.makeTransport()
        )
        let encInfo = try await encConn.connectAndAuthenticate()
        #expect(encInfo.isSessionEncrypted)
        try await encConn.echo()

        // 3. Attacker sends unencrypted frame on encrypted session -> rejected & disconnected
        encServer.setEncryptPostHandshakeResponses(false)
        await #expect(throws: SMBError.self) {
            try await encConn.echo()
        }
        await encConn.close()

        // 4. Encrypted share (SMB2_SHAREFLAG_ENCRYPT_DATA) rejects unencrypted response
        let shareServer = MockSMBWireServer(
            dialect: .v3_1_1,
            negotiatedCipher: .aes128GCM,
            shareFlags: 0x0000_8000,
            signSessionSetupResponse: true,
            encryptPostHandshakeResponses: true
        )
        let shareConn = SMBConnection(
            configuration: SMBClientConfiguration(
                host: "127.0.0.1",
                credential: .init(username: "alice", password: "secret"),
                authentication: .ntlmv2Only
            ),
            transport: shareServer.makeTransport()
        )
        _ = try await shareConn.connectAndAuthenticate()
        let tree = try await shareConn.treeConnect(shareName: "Private")
        #expect(tree.isEncrypted)
        shareServer.setEncryptPostHandshakeResponses(false)
        await #expect(throws: SMBError.self) {
            try await shareConn.treeDisconnect(treeID: tree.treeID)
        }
        await shareConn.close()
    }

    // MARK: - PV-09 (#1, #2, #3): Short Reads, Short Writes, and Truncated Downloads

    @Test("SMB2 short reads in compound, single-chunk, and pipelined multi-chunk paths preserve every byte")
    func smb2ShortReadsCompleteWithoutDroppingMiddleBytes() async throws {
        let content = Data((0..<(220 * 1024)).map { UInt8(($0 * 31 + 7) & 0xFF) })
        let server = MockSMBWireServer(
            dialect: .v2_1,
            files: ["Albums\\Track.flac": content],
            maxReadReplyBytes: 7_777
        )
        let client = SMBClient(
            configuration: SMBClientConfiguration(
                host: "127.0.0.1",
                credential: .guest,
                authentication: .ntlmv2Only,
                maxPipelineConcurrency: 4,
                preferredChunkSize: 65_536
            ),
            transportFactory: { server.makeTransport() }
        )

        // 1. Compound fast path falls back when server returns short read
        let head = try await client.readFile(share: "Music", path: "/Albums/Track.flac", range: 0..<30_000)
        #expect(head == content.prefix(30_000))

        // 2. Single-chunk reader path loops across short reads
        let reader = try await client.openReader(share: "Music", path: "/Albums/Track.flac")
        let single = try await reader.read(offset: 10_000, length: 40_000)
        #expect(single == content[10_000..<50_000])

        // 3. Multi-chunk pipelined path loops each slice across short reads
        let pipelined = try await reader.read(offset: 0, length: content.count)
        #expect(pipelined == content)
        await reader.close()
        await client.disconnect()
    }

    @Test("SMB2 short writes in writeFile and uploadFile loop until every byte is written")
    func smb2ShortWritesCompleteWithoutDroppingTailBytes() async throws {
        let payload = Data((0..<(150 * 1024)).map { UInt8(($0 * 17 + 3) & 0xFF) })
        let server = MockSMBWireServer(
            dialect: .v2_1,
            files: [:],
            maxWriteAcceptBytes: 11_111
        )
        let client = SMBClient(
            configuration: SMBClientConfiguration(
                host: "127.0.0.1",
                credential: .guest,
                authentication: .ntlmv2Only,
                maxPipelineConcurrency: 3,
                preferredChunkSize: 65_536
            ),
            transportFactory: { server.makeTransport() }
        )

        try await client.writeFile(share: "Music", path: "/written.flac", data: payload, createIntermediateDirectories: false)
        #expect(server.fileData(at: "written.flac") == payload)

        let localIn = FileManager.default.temporaryDirectory
            .appendingPathComponent("smb-upload-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: localIn) }
        try payload.write(to: localIn)

        try await client.uploadFile(from: localIn, share: "Music", path: "/uploaded.flac")
        #expect(server.fileData(at: "uploaded.flac") == payload)

        // Zero-byte write progress must throw rather than silently succeed.
        server.setMaxWriteAcceptBytes(0)
        do {
            try await client.writeFile(share: "Music", path: "/zero.flac", data: Data([1, 2, 3, 4]), createIntermediateDirectories: false)
            Issue.record("Expected SMBError when server accepts 0 bytes on WRITE")
        } catch is SMBError {
            // expected
        }
        await client.disconnect()
    }

    @Test("SMB2 downloadFile refuses to promote truncated downloads into destination file")
    func smb2DownloadFileRejectsTruncatedStream() async throws {
        let content = Data((0..<(100 * 1024)).map { UInt8($0 & 0xFF) })
        let server = MockSMBWireServer(
            dialect: .v2_1,
            files: ["Track.flac": content],
            truncateReadAfterOffset: 32_768
        )
        let client = SMBClient(
            configuration: SMBClientConfiguration(
                host: "127.0.0.1",
                credential: .guest,
                authentication: .ntlmv2Only,
                preferredChunkSize: 65_536
            ),
            transportFactory: { server.makeTransport() }
        )

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("smb-dl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("Track.flac")

        await #expect(throws: SMBError.self) {
            try await client.downloadFile(share: "Music", path: "/Track.flac", to: dest)
        }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(leftovers.isEmpty, "Staging .part file must be cleaned up on truncated download")
        await client.disconnect()
    }
}

// MARK: - Deterministic In-Memory SMB 2.1 / 3.1.1 Wire Mock

private final class MockSMBWireServer: @unchecked Sendable {
    private let lock = NSLock()
    let dialect: SMBDialect
    let serverSecurityMode: UInt16
    let negotiatedCipher: SMBCipher?
    let sessionFlags: UInt16
    let shareFlags: UInt32
    let signSessionSetupResponse: Bool
    private var signPostHandshakeResponses: Bool
    private var encryptPostHandshakeResponses: Bool
    let password: String

    private var files: [String: Data]
    private var maxReadReplyBytes: Int?
    private var maxWriteAcceptBytes: Int?
    private let truncateReadAfterOffset: Int?

    init(
        dialect: SMBDialect,
        serverSecurityMode: UInt16 = 0x0001,
        negotiatedCipher: SMBCipher? = nil,
        sessionFlags: UInt16 = 0,
        shareFlags: UInt32 = 0,
        signSessionSetupResponse: Bool = false,
        signPostHandshakeResponses: Bool = false,
        encryptPostHandshakeResponses: Bool = false,
        password: String = "secret",
        files: [String: Data] = [:],
        maxReadReplyBytes: Int? = nil,
        maxWriteAcceptBytes: Int? = nil,
        truncateReadAfterOffset: Int? = nil
    ) {
        self.dialect = dialect
        self.serverSecurityMode = serverSecurityMode
        self.negotiatedCipher = negotiatedCipher
        self.sessionFlags = sessionFlags
        self.shareFlags = shareFlags
        self.signSessionSetupResponse = signSessionSetupResponse
        self.signPostHandshakeResponses = signPostHandshakeResponses
        self.encryptPostHandshakeResponses = encryptPostHandshakeResponses
        self.password = password
        self.files = files
        self.maxReadReplyBytes = maxReadReplyBytes
        self.maxWriteAcceptBytes = maxWriteAcceptBytes
        self.truncateReadAfterOffset = truncateReadAfterOffset
    }

    func setEncryptPostHandshakeResponses(_ enabled: Bool) {
        lock.withLock { encryptPostHandshakeResponses = enabled }
    }

    func setMaxWriteAcceptBytes(_ cap: Int?) {
        lock.withLock { maxWriteAcceptBytes = cap }
    }

    func fileData(at path: String) -> Data? {
        lock.withLock { files[path] }
    }

    func makeTransport() -> any SMBTransport {
        MockSMBWireTransport(server: self)
    }

    fileprivate func snapshotFiles() -> [String: Data] { lock.withLock { files } }
    fileprivate func readFile(_ path: String) -> Data? { lock.withLock { files[path] } }
    fileprivate func createEmptyFile(_ path: String) { lock.withLock { files[path] = Data() } }
    fileprivate func writeFile(_ path: String, offset: Int, chunk: Data) -> Int {
        lock.withLock {
            let accepted: Int
            if let cap = maxWriteAcceptBytes {
                accepted = min(cap, chunk.count)
            } else {
                accepted = chunk.count
            }
            guard accepted > 0 else { return 0 }
            var cur = files[path] ?? Data()
            if cur.count < offset + accepted {
                cur.append(Data(count: (offset + accepted) - cur.count))
            }
            cur.replaceSubrange(offset..<(offset + accepted), with: chunk.prefix(accepted))
            files[path] = cur
            return accepted
        }
    }
    fileprivate func readSlice(_ path: String, offset: Int, length: Int) -> (status: NTStatus, data: Data) {
        lock.withLock {
            guard let content = files[path] else { return (.objectNameNotFound, Data()) }
            let effectiveLimit = truncateReadAfterOffset.map { min(content.count, $0) } ?? content.count
            guard offset < effectiveLimit else { return (.endOfFile, Data()) }
            var step = min(length, effectiveLimit - offset)
            if let cap = maxReadReplyBytes {
                step = min(step, cap)
            }
            return (.success, Data(content[offset..<(offset + step)]))
        }
    }
    fileprivate func shouldSignPostHandshake() -> Bool { lock.withLock { signPostHandshakeResponses } }
    fileprivate func shouldEncryptPostHandshake() -> Bool { lock.withLock { encryptPostHandshakeResponses } }
}

private final class MockSMBWireTransport: SMBTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let server: MockSMBWireServer
    private var inbox: [Data] = []
    private var waiters: [CheckedContinuation<Data, Error>] = []
    private var closed = false

    // Per-connection handshake & crypto state
    private var preauthHash = Data(count: 64)
    private let serverChallenge = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF])
    private var signingKey: Data?
    private var c2sKey: Data?
    private var s2cKey: Data?
    private var signingAlgorithm: SMBSigningAlgorithm = .hmacSHA256
    private var cipher: SMBCipher?
    private var sessionEstablished = false
    private var sessionSetupRound = 0

    // Open handles
    private var handles: [UInt64: String] = [:]
    private var nextHandle: UInt64 = 1

    init(server: MockSMBWireServer) {
        self.server = server
    }

    func connect() async throws {}

    func close() async {
        let pending = lock.withLock { () -> [CheckedContinuation<Data, Error>] in
            closed = true
            let w = waiters
            waiters.removeAll()
            return w
        }
        for w in pending { w.resume(throwing: SMBError.transportClosed) }
    }

    func receiveFrame() async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            lock.withLock {
                if closed {
                    cont.resume(throwing: SMBError.transportClosed)
                } else if !inbox.isEmpty {
                    cont.resume(returning: inbox.removeFirst())
                } else {
                    waiters.append(cont)
                }
            }
        }
    }

    func sendFrame(_ payload: Data) async throws {
        let reply = try lock.withLock { try handleFrame(payload) }
        guard !reply.isEmpty else { return }
        let waiter: CheckedContinuation<Data, Error>? = lock.withLock {
            if !waiters.isEmpty { return waiters.removeFirst() }
            inbox.append(reply)
            return nil
        }
        waiter?.resume(returning: reply)
    }

    private func updatePreauth(_ pdu: Data) {
        var buf = Data(capacity: preauthHash.count + pdu.count)
        buf.append(preauthHash)
        buf.append(pdu)
        preauthHash = Data(SHA512.hash(data: buf))
    }

    private func handleFrame(_ frame: Data) throws -> Data {
        var plaintext = frame
        if frame.count >= 4, Array(frame.prefix(4)) == SMB2TransformHeader.protocolMagic {
            guard let cipher, let c2sKey else {
                throw SMBError.encryptionFailed("Mock server missing decryption key")
            }
            let (_, pt) = try SMBCrypto.decryptTransform(frame: frame, cipher: cipher, key: c2sKey)
            plaintext = pt
        }

        let requests = try SMB2Header.splitCompoundChain(plaintext)
        var compoundOut = Data()
        var lastOpenedHandle: UInt64 = 0
        let isPostHandshakeFrame = sessionEstablished

        for (idx, item) in requests.enumerated() {
            let hdr = item.header
            let body = Data(item.rawPDU.dropFirst(64))
            if hdr.command == .cancel { continue }

            let is311 = server.dialect == .v3_1_1
            if is311 && (hdr.command == .negotiate || hdr.command == .sessionSetup) {
                updatePreauth(item.rawPDU)
            }

            let (status, respBody, isFinalSessionSetup) = try dispatch(
                command: hdr.command,
                flags: hdr.flags,
                body: body,
                lastOpenedHandle: &lastOpenedHandle
            )

            let shouldEncrypt = isPostHandshakeFrame && server.shouldEncryptPostHandshake() && cipher != nil && s2cKey != nil
            let shouldSign: Bool
            if shouldEncrypt {
                shouldSign = false
            } else if isFinalSessionSetup {
                shouldSign = server.signSessionSetupResponse && signingKey != nil
            } else if isPostHandshakeFrame {
                shouldSign = server.shouldSignPostHandshake() && signingKey != nil
            } else {
                shouldSign = false
            }

            var respFlags = SMBHeaderFlags.serverToRedirector.union(hdr.flags.intersection(.relatedOperations))
            if shouldSign { respFlags.insert(.signed) }

            let respHdr = SMB2Header(
                creditCharge: hdr.creditCharge,
                status: status,
                command: hdr.command,
                creditRequestResponse: max(32, hdr.creditRequestResponse),
                flags: respFlags,
                nextCommand: 0,
                messageID: hdr.messageID,
                treeID: hdr.command == .treeConnect ? 1 : hdr.treeID,
                sessionID: hdr.command == .negotiate ? 0 : 0x2001
            )
            var pdu = Data()
            pdu.append(respHdr.encoded())
            pdu.append(respBody)
            if idx + 1 < requests.count {
                let pad = (8 - (pdu.count % 8)) % 8
                if pad > 0 { pdu.append(Data(count: pad)) }
                var nextOff = UInt32(pdu.count).littleEndian
                withUnsafeBytes(of: &nextOff) { pdu.replaceSubrange(20..<24, with: $0) }
            }

            if is311 && (hdr.command == .negotiate || (hdr.command == .sessionSetup && status == .moreProcessingRequired)) {
                updatePreauth(pdu)
            }

            if shouldSign, let key = signingKey {
                let sig = try SMBCrypto.signPDU(pdu, algorithm: signingAlgorithm, signingKey: key)
                pdu.replaceSubrange(48..<64, with: sig)
            }

            compoundOut.append(pdu)
        }

        if isPostHandshakeFrame && server.shouldEncryptPostHandshake(), let cipher, let s2cKey {
            return try SMBCrypto.encryptTransform(
                plaintext: compoundOut,
                sessionID: 0x2001,
                cipher: cipher,
                key: s2cKey
            )
        }
        return compoundOut
    }

    private func dispatch(
        command: SMBCommand,
        flags: SMBHeaderFlags,
        body: Data,
        lastOpenedHandle: inout UInt64
    ) throws -> (NTStatus, Data, Bool) {
        switch command {
        case .negotiate:
            var w = BinaryWriter(capacity: 128)
            w.writeUInt16LE(65)
            w.writeUInt16LE(server.serverSecurityMode)
            w.writeUInt16LE(server.dialect.rawValue)
            let includeCipherCtx = server.dialect == .v3_1_1 && server.negotiatedCipher != nil
            w.writeUInt16LE(includeCipherCtx ? 1 : 0) // NegotiateContextCount
            w.writeUUID(UUID())
            var caps: UInt32 = 0x0000_0004 // LARGE_MTU
            if (server.dialect == .v3_0 || server.dialect == .v3_0_2) && server.negotiatedCipher != nil {
                caps |= 0x0000_0040
            }
            w.writeUInt32LE(caps)
            w.writeUInt32LE(1_048_576) // maxTransact
            w.writeUInt32LE(1_048_576) // maxRead
            w.writeUInt32LE(1_048_576) // maxWrite
            w.writeUInt64LE(0); w.writeUInt64LE(0)
            w.writeUInt16LE(128); w.writeUInt16LE(0) // sec buf
            let ctxOffsetPos = w.count
            w.writeUInt32LE(0) // NegotiateContextOffset
            if includeCipherCtx, let selectedCipher = server.negotiatedCipher {
                let pad = (8 - ((64 + w.count) % 8)) % 8
                w.writeZeros(pad)
                w.patchUInt32LE(at: ctxOffsetPos, value: UInt32(64 + w.count))
                w.writeUInt16LE(0x0002) // ENCRYPTION_CAPABILITIES
                w.writeUInt16LE(4)
                w.writeUInt32LE(0)
                w.writeUInt16LE(1)
                w.writeUInt16LE(selectedCipher.rawValue)
            }
            signingAlgorithm = server.dialect >= .v3_0 ? .aes128CMAC : .hmacSHA256
            cipher = server.negotiatedCipher
            return (.success, w.data, false)

        case .sessionSetup:
            sessionSetupRound += 1
            if sessionSetupRound == 1 {
                // Return NTLMSSP Type 2 Challenge (without KEY_EXCH so exportedSessionKey == sessionBaseKey)
                let type2 = buildNTLMType2Challenge()
                var w = BinaryWriter(capacity: 8 + type2.count)
                w.writeUInt16LE(9)
                w.writeUInt16LE(0)
                w.writeUInt16LE(UInt16(64 + 8))
                w.writeUInt16LE(UInt16(type2.count))
                w.writeBytes(type2)
                return (.moreProcessingRequired, w.data, false)
            }
            // Round 2: derive the exact same session key from NTLMv2 Type 3 message
            deriveServerKeysFromSessionSetupBody(body)
            sessionEstablished = true
            var w = BinaryWriter(capacity: 8)
            w.writeUInt16LE(9)
            w.writeUInt16LE(server.sessionFlags)
            w.writeUInt16LE(0)
            w.writeUInt16LE(0)
            return (.success, w.data, true)

        case .treeConnect:
            var w = BinaryWriter(capacity: 16)
            w.writeUInt16LE(16)
            w.writeUInt8(1) // Disk
            w.writeUInt8(0)
            w.writeUInt32LE(server.shareFlags)
            w.writeUInt32LE(0)
            w.writeUInt32LE(0x001F_01FF)
            return (.success, w.data, false)

        case .treeDisconnect, .echo, .logoff, .flush:
            var w = BinaryWriter(capacity: 4)
            w.writeUInt16LE(4); w.writeUInt16LE(0)
            return (.success, w.data, false)

        case .create:
            var r = BinaryReader(body)
            _ = try? r.skip(36)
            let disposition = (try? r.readUInt32LE()) ?? 1
            _ = try? r.skip(4)
            let nameOff = Int((try? r.readUInt16LE()) ?? 0)
            let nameLen = Int((try? r.readUInt16LE()) ?? 0)
            let relOff = max(0, nameOff - 64)
            let path: String
            if nameLen > 0, relOff + nameLen <= body.count {
                let nameBytes = body.subdata(in: relOff..<(relOff + nameLen))
                path = String(data: nameBytes, encoding: .utf16LittleEndian) ?? ""
            } else {
                path = ""
            }
            if disposition == SMBTreeOperations.overwriteIf || disposition == SMBTreeOperations.create {
                server.createEmptyFile(path)
            } else if server.readFile(path) == nil {
                return (.objectNameNotFound, Data(count: 8), false)
            }
            let fileSize = UInt64(server.readFile(path)?.count ?? 0)
            let hid = nextHandle
            nextHandle += 1
            handles[hid] = path
            lastOpenedHandle = hid

            var w = BinaryWriter(capacity: 88)
            w.writeUInt16LE(89)
            w.writeUInt8(0); w.writeUInt8(0)
            w.writeUInt32LE(1)
            w.writeZeros(32)
            w.writeUInt64LE(fileSize)
            w.writeUInt64LE(fileSize)
            w.writeUInt32LE(SMBTreeOperations.attrNormal)
            w.writeUInt32LE(0)
            w.writeUInt64LE(hid); w.writeUInt64LE(hid)
            w.writeUInt32LE(0); w.writeUInt32LE(0)
            return (.success, w.data, false)

        case .read:
            var r = BinaryReader(body)
            _ = try? r.skip(4)
            let reqLen = Int((try? r.readUInt32LE()) ?? 0)
            let reqOff = Int((try? r.readUInt64LE()) ?? 0)
            let fid = (try? r.readUInt64LE()) ?? 0
            let hid = flags.contains(.relatedOperations) ? lastOpenedHandle : fid
            guard let path = handles[hid] else { return (.fileClosed, Data(count: 8), false) }
            let (status, slice) = server.readSlice(path, offset: reqOff, length: reqLen)
            if status != .success {
                return (status, Data(count: 8), false)
            }
            var w = BinaryWriter(capacity: 16 + slice.count)
            w.writeUInt16LE(17)
            w.writeUInt8(80) // DataOffset = 64 + 16
            w.writeUInt8(0)
            w.writeUInt32LE(UInt32(slice.count))
            w.writeUInt32LE(0)
            w.writeUInt32LE(0)
            w.writeBytes(slice)
            return (.success, w.data, false)

        case .write:
            var r = BinaryReader(body)
            _ = try? r.skip(2)
            let dataOff = Int((try? r.readUInt16LE()) ?? 0)
            let dataLen = Int((try? r.readUInt32LE()) ?? 0)
            let writeOff = Int((try? r.readUInt64LE()) ?? 0)
            let fid = (try? r.readUInt64LE()) ?? 0
            let hid = flags.contains(.relatedOperations) ? lastOpenedHandle : fid
            guard let path = handles[hid] else { return (.fileClosed, Data(count: 8), false) }
            let relOff = max(0, dataOff - 64)
            guard relOff + dataLen <= body.count else { return (.invalidParameter, Data(count: 8), false) }
            let chunk = body.subdata(in: relOff..<(relOff + dataLen))
            let written = server.writeFile(path, offset: writeOff, chunk: chunk)
            var w = BinaryWriter(capacity: 16)
            w.writeUInt16LE(17)
            w.writeUInt16LE(0)
            w.writeUInt32LE(UInt32(written))
            w.writeUInt32LE(0)
            w.writeUInt16LE(0)
            w.writeUInt16LE(0)
            return (.success, w.data, false)

        case .close:
            var r = BinaryReader(body)
            _ = try? r.skip(8)
            let fid = (try? r.readUInt64LE()) ?? 0
            handles.removeValue(forKey: flags.contains(.relatedOperations) ? lastOpenedHandle : fid)
            var w = BinaryWriter(capacity: 60)
            w.writeUInt16LE(60)
            w.writeZeros(58)
            return (.success, w.data, false)

        default:
            return (.notSupported, Data(count: 8), false)
        }
    }

    private func buildNTLMType2Challenge() -> Data {
        // Minimal NTLMSSP Type 2 Challenge with Unicode + NTLM + ExtendedSec + TargetInfo (no KEY_EXCH)
        let flags: UInt32 = 0x0000_0001 | 0x0000_0200 | 0x0008_0000 | 0x0080_0000 | 0x2000_0000
        let targetInfo = Data([0, 0, 0, 0]) // MsvAvEOL
        var w = BinaryWriter(capacity: 56 + targetInfo.count)
        w.writeBytes(Data("NTLMSSP\0".utf8))
        w.writeUInt32LE(2)
        w.writeUInt16LE(0); w.writeUInt16LE(0); w.writeUInt32LE(56)
        w.writeUInt32LE(flags)
        w.writeBytes(serverChallenge)
        w.writeZeros(8)
        w.writeUInt16LE(UInt16(targetInfo.count))
        w.writeUInt16LE(UInt16(targetInfo.count))
        w.writeUInt32LE(56)
        w.writeZeros(8)
        w.writeBytes(targetInfo)
        return w.data
    }

    private func deriveServerKeysFromSessionSetupBody(_ body: Data) {
        let sig = Data("NTLMSSP\0".utf8)
        guard let sigRange = body.range(of: sig) else { return }
        let type3 = Data(body[sigRange.lowerBound...])
        guard type3.count >= 64 else { return }
        var r = BinaryReader(type3)
        guard (try? r.skip(20)) != nil,
              let ntLen = try? r.readUInt16LE(),
              (try? r.readUInt16LE()) != nil,
              let ntOff = try? r.readUInt32LE(),
              let domLen = try? r.readUInt16LE(),
              (try? r.readUInt16LE()) != nil,
              let domOff = try? r.readUInt32LE(),
              let usrLen = try? r.readUInt16LE(),
              (try? r.readUInt16LE()) != nil,
              let usrOff = try? r.readUInt32LE(),
              ntLen >= 16,
              Int(ntOff) + 16 <= type3.count,
              Int(domOff) + Int(domLen) <= type3.count,
              Int(usrOff) + Int(usrLen) <= type3.count else { return }

        let ntProofStr = type3.subdata(in: Int(ntOff)..<(Int(ntOff) + 16))
        let domain = String(data: type3.subdata(in: Int(domOff)..<(Int(domOff) + Int(domLen))), encoding: .utf16LittleEndian) ?? ""
        let user = String(data: type3.subdata(in: Int(usrOff)..<(Int(usrOff) + Int(usrLen))), encoding: .utf16LittleEndian) ?? ""

        let pwUTF16 = server.password.data(using: .utf16LittleEndian) ?? Data()
        let ntHash = SMBCrypto.md4(pwUTF16)
        let identity = (user.uppercased() + domain).data(using: .utf16LittleEndian) ?? Data()
        let responseKeyNT = SMBCrypto.hmacMD5(key: ntHash, message: identity)
        let sessionKey16 = SMBCrypto.hmacMD5(key: responseKeyNT, message: ntProofStr)

        switch server.dialect {
        case .v2_0_2, .v2_1:
            signingKey = sessionKey16
        case .v3_0, .v3_0_2:
            signingKey = SMBCrypto.deriveKeySP800_108(ki: sessionKey16, labelASCIIWithNull: "SMB2AESCMAC", context: Data("SmbSign\0".utf8), bitLength: 128)
            if server.negotiatedCipher != nil {
                c2sKey = SMBCrypto.deriveKeySP800_108(ki: sessionKey16, labelASCIIWithNull: "SMB2AESCCM", context: Data("ServerIn \0".utf8), bitLength: 128)
                s2cKey = SMBCrypto.deriveKeySP800_108(ki: sessionKey16, labelASCIIWithNull: "SMB2AESCCM", context: Data("ServerOut\0".utf8), bitLength: 128)
            }
        case .v3_1_1:
            signingKey = SMBCrypto.deriveKeySP800_108(ki: sessionKey16, labelASCIIWithNull: "SMBSigningKey", context: preauthHash, bitLength: 128)
            if let cipher = server.negotiatedCipher {
                let bits = cipher.keyByteCount * 8
                c2sKey = SMBCrypto.deriveKeySP800_108(ki: sessionKey16, labelASCIIWithNull: "SMBC2SCipherKey", context: preauthHash, bitLength: bits)
                s2cKey = SMBCrypto.deriveKeySP800_108(ki: sessionKey16, labelASCIIWithNull: "SMBS2CCipherKey", context: preauthHash, bitLength: bits)
            }
        }
    }
}
