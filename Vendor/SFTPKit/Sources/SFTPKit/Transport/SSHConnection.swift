import CryptoKit
import Darwin
import Foundation

/// SSH authentication credentials supported by `SFTPKit`.
public enum SFTPAuthentication: Sendable {
    /// Tries RFC 4252 `"password"` and automatically answers RFC 4256 `"keyboard-interactive"` PAM prompts if requested by server.
    case password(username: String, password: String)
    /// Authenticates via parsed `SSHPrivateKey` (Ed25519, ECDSA P-256/384/521, or RSA `rsa-sha2-512` / `rsa-sha2-256` / `ssh-rsa`).
    case privateKey(username: String, key: SSHPrivateKey)
}

/// Host key validation callback invoked synchronously during SSH key exchange before any user credentials are sent.
public typealias SSHHostKeyValidator = @Sendable (_ hostKey: SSHHostPublicKey) throws -> Void

/// Pure-Swift 6 SSHv2 connection actor managing version banner exchange, strict-KEX (`curve25519-sha256` / `ecdh-sha2-nistp256`),
/// mid-session rekeying, host-key TOFU verification, user authentication, and a flow-controlled `"sftp"` subsystem channel.
actor SSHConnection {
    private static let clientBanner = "SSH-2.0-SFTPKit_1.0"
    private static let initialLocalWindow: UInt32 = 4 * 1024 * 1024 // 4 MiB
    private static let windowRefillThreshold: UInt32 = 2 * 1024 * 1024
    private static let localMaxPacketSize: UInt32 = 262_144

    // SSH message numbers (RFC 4253 / 4252 / 4254 / 4256 / 8308)
    private static let msgDisconnect: UInt8          = 1
    private static let msgIgnore: UInt8              = 2
    private static let msgUnimplemented: UInt8       = 3
    private static let msgDebug: UInt8               = 4
    private static let msgServiceRequest: UInt8      = 5
    private static let msgServiceAccept: UInt8       = 6
    private static let msgExtInfo: UInt8             = 7
    private static let msgKexInit: UInt8             = 20
    private static let msgNewKeys: UInt8             = 21
    private static let msgEcdhInit: UInt8            = 30
    private static let msgEcdhReply: UInt8           = 31
    private static let msgUserAuthRequest: UInt8     = 50
    private static let msgUserAuthFailure: UInt8     = 51
    private static let msgUserAuthSuccess: UInt8     = 52
    private static let msgUserAuthBanner: UInt8      = 53
    private static let msgUserAuthPkOK: UInt8        = 60 // also SSH_MSG_USERAUTH_INFO_REQUEST
    private static let msgUserAuthInfoResponse: UInt8 = 61
    private static let msgGlobalRequest: UInt8       = 80
    private static let msgRequestFailure: UInt8      = 82
    private static let msgChannelOpen: UInt8         = 90
    private static let msgChannelOpenConfirm: UInt8  = 91
    private static let msgChannelOpenFailure: UInt8  = 92
    private static let msgChannelWindowAdjust: UInt8 = 93
    private static let msgChannelData: UInt8         = 94
    private static let msgChannelExtendedData: UInt8 = 95
    private static let msgChannelEOF: UInt8          = 96
    private static let msgChannelClose: UInt8        = 97
    private static let msgChannelRequest: UInt8      = 98
    private static let msgChannelSuccess: UInt8      = 99
    private static let msgChannelFailure: UInt8      = 100

    private let transport: any SSHTransport
    private let cipherPreference: SFTPCipherPreference
    private let hostKeyValidator: SSHHostKeyValidator

    private var rawBuffer = Data()
    private var inboundCipher: any SSHPacketCipher = PlaintextSSHCipher()
    private var outboundCipher: any SSHPacketCipher = PlaintextSSHCipher()
    private var inboundSeq: UInt32 = 0
    private var outboundSeq: UInt32 = 0

    private var serverBanner = ""
    private var sessionID: Data?
    private var strictKexActive = false
    private var initialKexDone = false
    private var serverSigAlgs: [String]?

    private let localChannelID: UInt32 = 0
    private var remoteChannelID: UInt32 = 0
    private var remoteWindowBytes: UInt64 = 0
    private var remoteMaxPacketSize: Int = 32_768
    private var localWindowConsumedSinceAdjust: UInt32 = 0
    private var windowWaiters: [CheckedContinuation<Void, Error>] = []

    private var sftpStreamBuffer = Data()
    private var sftpPacketWaiters: [CheckedContinuation<Data, Error>] = []
    private var readySFTPPackets: [Data] = []
    private var frameSendBusy = false
    private var frameSendWaiters: [CheckedContinuation<Void, Never>] = []
    private var packetSendBusy = false
    private var packetSendWaiters: [CheckedContinuation<Void, Never>] = []
    private var readerLoopTask: Task<Void, Never>?
    private(set) var terminalError: Error?
    private(set) var isClosed = false

    init(
        transport: any SSHTransport,
        cipherPreference: SFTPCipherPreference,
        hostKeyValidator: @escaping SSHHostKeyValidator
    ) {
        self.transport = transport
        self.cipherPreference = cipherPreference
        self.hostKeyValidator = hostKeyValidator
    }

    func establishSFTPSubsystem(authentication: SFTPAuthentication) async throws {
        try await transport.connect()
        try await exchangeBanners()
        try await performKeyExchange(serverKexInitPayload: nil)
        initialKexDone = true
        try await authenticate(authentication)
        try await openSFTPChannel()
        startBackgroundReader()
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        let err = terminalError ?? SFTPError.channelClosed
        terminalError = err
        readerLoopTask?.cancel()
        readerLoopTask = nil
        await transport.close()

        let wWaiters = windowWaiters
        windowWaiters.removeAll()
        for w in wWaiters { w.resume(throwing: err) }

        let pWaiters = sftpPacketWaiters
        sftpPacketWaiters.removeAll()
        for p in pWaiters { p.resume(throwing: err) }
    }

    var isActive: Bool {
        !isClosed && terminalError == nil
    }

    // MARK: - SFTP Frame Send & Receive over SSH Session Channel

    func sendSFTPFrame(_ sftpBody: Data) async throws {
        await acquireFrameSendLock()
        defer { releaseFrameSendLock() }

        if let terminalError { throw terminalError }
        guard !isClosed else { throw SFTPError.channelClosed }

        var framed = SSHWriter(capacity: 4 + sftpBody.count)
        framed.writeUInt32(UInt32(sftpBody.count))
        framed.writeRawBytes(sftpBody)
        let full = framed.data

        var offset = full.startIndex
        while offset < full.endIndex {
            while remoteWindowBytes == 0 {
                if let terminalError { throw terminalError }
                guard !isClosed else { throw SFTPError.channelClosed }
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    self.windowWaiters.append(cont)
                }
            }
            let allowed = min(
                full.endIndex - offset,
                max(1024, remoteMaxPacketSize - 64),
                Int(min(remoteWindowBytes, UInt64(Int.max)))
            )
            let chunk = full[offset..<(offset + allowed)]
            remoteWindowBytes -= UInt64(allowed)
            offset += allowed

            var pkt = SSHWriter(capacity: 9 + allowed)
            pkt.writeByte(Self.msgChannelData)
            pkt.writeUInt32(remoteChannelID)
            pkt.writeDataSliceString(chunk)
            try await sendPacket(pkt.data)
        }
    }

    private func acquireFrameSendLock() async {
        if !frameSendBusy {
            frameSendBusy = true
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            frameSendWaiters.append(cont)
        }
    }

    private func releaseFrameSendLock() {
        if !frameSendWaiters.isEmpty {
            let next = frameSendWaiters.removeFirst()
            next.resume()
        } else {
            frameSendBusy = false
        }
    }

    private func acquirePacketSendLock() async {
        if !packetSendBusy {
            packetSendBusy = true
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            packetSendWaiters.append(cont)
        }
    }

    private func releasePacketSendLock() {
        if !packetSendWaiters.isEmpty {
            let next = packetSendWaiters.removeFirst()
            next.resume()
        } else {
            packetSendBusy = false
        }
    }

    func receiveSFTPFrame() async throws -> Data {
        if !readySFTPPackets.isEmpty {
            return readySFTPPackets.removeFirst()
        }
        if let terminalError { throw terminalError }
        guard !isClosed else { throw SFTPError.channelClosed }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            self.sftpPacketWaiters.append(cont)
        }
    }

    // MARK: - Banner & Key Exchange

    private func exchangeBanners() async throws {
        try await transport.send(Data("\(Self.clientBanner)\r\n".utf8))

        let maxBannerScan = 16_384
        while true {
            if let lfIndex = rawBuffer.firstIndex(of: 0x0A) {
                let lineData = rawBuffer.subdata(in: rawBuffer.startIndex..<lfIndex)
                rawBuffer.removeSubrange(rawBuffer.startIndex...lfIndex)
                var line = String(decoding: lineData, as: UTF8.self)
                if line.hasSuffix("\r") { line.removeLast() }
                if line.hasPrefix("SSH-2.0-") || line.hasPrefix("SSH-1.99-") {
                    self.serverBanner = line
                    return
                }
                // RFC 4253 §4.2 allows optional pre-banner lines not starting with "SSH-".
                if rawBuffer.count > maxBannerScan {
                    throw SFTPError.protocolError("Excessive pre-banner output from SSH server")
                }
                continue
            }
            if rawBuffer.count > maxBannerScan {
                throw SFTPError.protocolError("Invalid or oversized SSH server identification banner")
            }
            let chunk = try await transport.receive(maxBytes: 4096)
            if chunk.isEmpty { throw SFTPError.channelClosed }
            rawBuffer.append(chunk)
        }
    }

    private func performKeyExchange(serverKexInitPayload existingServerKex: Data?) async throws {
        var kexList = [
            "curve25519-sha256",
            "curve25519-sha256@libssh.org",
            "ecdh-sha2-nistp256",
        ]
        if !initialKexDone {
            kexList.append(contentsOf: ["ext-info-c", "kex-strict-c-v00@openssh.com"])
        }
        let hostKeyAlgs = [
            "ssh-ed25519",
            "ecdsa-sha2-nistp256",
            "ecdsa-sha2-nistp384",
            "ecdsa-sha2-nistp521",
            "rsa-sha2-512",
            "rsa-sha2-256",
            "ssh-rsa",
        ]
        let ciphers: [String]
        switch cipherPreference {
        case .automatic:
            ciphers = ["aes128-gcm@openssh.com", "aes256-gcm@openssh.com", "aes128-ctr", "aes256-ctr"]
        case .preferAESCTR:
            ciphers = ["aes128-ctr", "aes256-ctr", "aes128-gcm@openssh.com", "aes256-gcm@openssh.com"]
        }
        let macs = [
            "hmac-sha2-256-etm@openssh.com",
            "hmac-sha2-512-etm@openssh.com",
            "hmac-sha2-256",
            "hmac-sha2-512",
            "hmac-sha1",
        ]
        let compression = ["none"]

        var kw = SSHWriter(capacity: 512)
        kw.writeByte(Self.msgKexInit)
        kw.writeRawBytes(PlaintextSSHCipher.randomBytes(count: 16))
        kw.writeNameList(kexList)
        kw.writeNameList(hostKeyAlgs)
        kw.writeNameList(ciphers)
        kw.writeNameList(ciphers)
        kw.writeNameList(macs)
        kw.writeNameList(macs)
        kw.writeNameList(compression)
        kw.writeNameList(compression)
        kw.writeNameList([])
        kw.writeNameList([])
        kw.writeBool(false) // first_kex_packet_follows
        kw.writeUInt32(0)
        let clientKexPayload = kw.data
        try await sendPacket(clientKexPayload)

        let serverKexPayload: Data
        if let existingServerKex {
            serverKexPayload = existingServerKex
        } else {
            serverKexPayload = try await readSpecificPacketDuringKex(expected: Self.msgKexInit)
        }

        var sr = SSHReader(data: serverKexPayload)
        _ = try sr.readByte() // 20
        _ = try sr.readFixedBytes(16)
        let sKex = try sr.readNameList()
        let sHostKey = try sr.readNameList()
        let sCipherC2S = try sr.readNameList()
        let sCipherS2C = try sr.readNameList()
        let sMacC2S = try sr.readNameList()
        let sMacS2C = try sr.readNameList()
        let sCompC2S = try sr.readNameList()
        let sCompS2C = try sr.readNameList()
        _ = try sr.readNameList()
        _ = try sr.readNameList()
        let firstFollows = try sr.readBool()

        if !initialKexDone, sKex.contains("kex-strict-s-v00@openssh.com") {
            strictKexActive = true
        }

        guard let chosenKex = Self.negotiate(client: ["curve25519-sha256", "curve25519-sha256@libssh.org", "ecdh-sha2-nistp256"], server: sKex),
              let chosenHostKey = Self.negotiate(client: hostKeyAlgs, server: sHostKey),
              let chosenCipherC2S = Self.negotiate(client: ciphers, server: sCipherC2S),
              let chosenCipherS2C = Self.negotiate(client: ciphers, server: sCipherS2C),
              Self.negotiate(client: compression, server: sCompC2S) == "none",
              Self.negotiate(client: compression, server: sCompS2C) == "none" else {
            throw SFTPError.keyExchangeFailed("No compatible SSH KEX, host key, cipher, or compression algorithms")
        }

        let isGCMC2S = chosenCipherC2S.hasSuffix("-gcm@openssh.com")
        let isGCMS2C = chosenCipherS2C.hasSuffix("-gcm@openssh.com")
        let chosenMacC2S = isGCMC2S ? "aead" : (Self.negotiate(client: macs, server: sMacC2S) ?? "")
        let chosenMacS2C = isGCMS2C ? "aead" : (Self.negotiate(client: macs, server: sMacS2C) ?? "")
        if (!isGCMC2S && chosenMacC2S.isEmpty) || (!isGCMS2C && chosenMacS2C.isEmpty) {
            throw SFTPError.keyExchangeFailed("No compatible SSH MAC algorithm")
        }

        if firstFollows && (chosenKex != sKex.first || chosenHostKey != sHostKey.first) {
            // Discard server's wrong guessed KEX packet per RFC 4253 §7.1
            _ = try await readRawTransportPacket()
        }

        // Perform ECDH key agreement
        let clientPubBytes: Data
        let computeSharedSecret: (Data) throws -> Data

        if chosenKex == "ecdh-sha2-nistp256" {
            let priv = P256.KeyAgreement.PrivateKey()
            clientPubBytes = priv.publicKey.x963Representation
            computeSharedSecret = { serverBytes in
                let sPub = try P256.KeyAgreement.PublicKey(x963Representation: serverBytes)
                let secret = try priv.sharedSecretFromKeyAgreement(with: sPub)
                return secret.withUnsafeBytes { Data($0) }
            }
        } else {
            let priv = Curve25519.KeyAgreement.PrivateKey()
            clientPubBytes = priv.publicKey.rawRepresentation
            computeSharedSecret = { serverBytes in
                let sPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverBytes)
                let secret = try priv.sharedSecretFromKeyAgreement(with: sPub)
                let raw = secret.withUnsafeBytes { Data($0) }
                if raw.allSatisfy({ $0 == 0 }) {
                    throw SFTPError.keyExchangeFailed("Rejected all-zero Curve25519 shared secret")
                }
                return raw
            }
        }

        var initPkt = SSHWriter(capacity: 5 + clientPubBytes.count)
        initPkt.writeByte(Self.msgEcdhInit)
        initPkt.writeDataString(clientPubBytes)
        try await sendPacket(initPkt.data)

        let replyPayload = try await readSpecificPacketDuringKex(expected: Self.msgEcdhReply)
        var rr = SSHReader(data: replyPayload)
        _ = try rr.readByte() // 31
        let hostKeyBlob = try rr.readDataString(maxLength: 32_768)
        let serverPubBytes = try rr.readDataString(maxLength: 512)
        let exchangeSigBlob = try rr.readDataString(maxLength: 32_768)

        let sharedSecretRaw = try computeSharedSecret(serverPubBytes)
        var mpintKWriter = SSHWriter(capacity: sharedSecretRaw.count + 8)
        mpintKWriter.writeMPInt(sharedSecretRaw)
        let mpintK = mpintKWriter.data

        // Compute exchange hash H = SHA256(V_C || V_S || I_C || I_S || K_S || Q_C || Q_S || K)
        var hw = SSHWriter(capacity: clientKexPayload.count + serverKexPayload.count + hostKeyBlob.count + 256)
        hw.writeString(Self.clientBanner)
        hw.writeString(serverBanner)
        hw.writeDataString(clientKexPayload)
        hw.writeDataString(serverKexPayload)
        hw.writeDataString(hostKeyBlob)
        hw.writeDataString(clientPubBytes)
        hw.writeDataString(serverPubBytes)
        hw.writeRawBytes(mpintK)
        let exchangeHash = Data(SHA256.hash(data: hw.data))

        if sessionID == nil {
            sessionID = exchangeHash
        }
        guard let sid = sessionID else { throw SFTPError.keyExchangeFailed("Missing SSH session ID") }

        // Verify host key signature over H & run caller's TOFU validator
        let hostPublicKey = try SSHHostPublicKey(rawWireBytes: hostKeyBlob)
        guard try hostPublicKey.verify(signatureBlob: exchangeSigBlob, over: exchangeHash) else {
            throw SFTPError.keyExchangeFailed("SSH server host key signature verification failed")
        }
        try hostKeyValidator(hostPublicKey)

        // Send & receive SSH_MSG_NEWKEYS
        try await sendPacket(Data([Self.msgNewKeys]))
        if strictKexActive {
            outboundSeq = 0
        }
        _ = try await readSpecificPacketDuringKex(expected: Self.msgNewKeys)
        if strictKexActive {
            inboundSeq = 0
        }

        // Install derived C2S and S2C ciphers
        self.outboundCipher = try Self.makeCipher(
            cipherName: chosenCipherC2S,
            macName: chosenMacC2S,
            ivLetter: 0x41, // 'A'
            keyLetter: 0x43, // 'C'
            macLetter: 0x45, // 'E'
            mpintK: mpintK,
            exchangeHash: exchangeHash,
            sessionID: sid
        )
        self.inboundCipher = try Self.makeCipher(
            cipherName: chosenCipherS2C,
            macName: chosenMacS2C,
            ivLetter: 0x42, // 'B'
            keyLetter: 0x44, // 'D'
            macLetter: 0x46, // 'F'
            mpintK: mpintK,
            exchangeHash: exchangeHash,
            sessionID: sid
        )
    }

    // MARK: - User Authentication (`ssh-userauth`)

    private func authenticate(_ auth: SFTPAuthentication) async throws {
        var svc = SSHWriter(capacity: 24)
        svc.writeByte(Self.msgServiceRequest)
        svc.writeString("ssh-userauth")
        try await sendPacket(svc.data)

        while true {
            let pkt = try await readNextControlPacket()
            if pkt.first == Self.msgServiceAccept { break }
        }

        switch auth {
        case .password(let username, let password):
            try await authenticateWithPassword(username: username, password: password)
        case .privateKey(let username, let key):
            try await authenticateWithPrivateKey(username: username, key: key)
        }
    }

    private func authenticateWithPassword(username: String, password: String) async throws {
        var req = SSHWriter(capacity: 128)
        req.writeByte(Self.msgUserAuthRequest)
        req.writeString(username)
        req.writeString("ssh-connection")
        req.writeString("password")
        req.writeBool(false)
        req.writeString(password)
        try await sendPacket(req.data)

        while true {
            let pkt = try await readNextControlPacket()
            guard let msg = pkt.first else { continue }
            switch msg {
            case Self.msgUserAuthSuccess:
                return
            case Self.msgUserAuthBanner:
                continue
            case Self.msgUserAuthFailure:
                var r = SSHReader(data: pkt)
                _ = try r.readByte()
                let avail = try r.readNameList()
                if avail.contains("keyboard-interactive") {
                    try await authenticateKeyboardInteractive(username: username, password: password)
                    return
                }
                throw SFTPError.authenticationFailed
            default:
                throw SFTPError.authenticationFailed
            }
        }
    }

    private func authenticateKeyboardInteractive(username: String, password: String) async throws {
        var req = SSHWriter(capacity: 128)
        req.writeByte(Self.msgUserAuthRequest)
        req.writeString(username)
        req.writeString("ssh-connection")
        req.writeString("keyboard-interactive")
        req.writeString("") // language
        req.writeString("") // submethods
        try await sendPacket(req.data)

        var promptsAnswered = 0
        while true {
            let pkt = try await readNextControlPacket()
            guard let msg = pkt.first else { continue }
            switch msg {
            case Self.msgUserAuthSuccess:
                return
            case Self.msgUserAuthBanner:
                continue
            case Self.msgUserAuthPkOK: // 60 == SSH_MSG_USERAUTH_INFO_REQUEST
                var r = SSHReader(data: pkt)
                _ = try r.readByte()
                _ = try r.readString() // name
                _ = try r.readString() // instruction
                _ = try r.readString() // language
                let numPrompts = Int(try r.readUInt32())
                guard numPrompts <= 16, promptsAnswered <= 4 else {
                    throw SFTPError.authenticationFailed
                }
                var resp = SSHWriter(capacity: 64)
                resp.writeByte(Self.msgUserAuthInfoResponse)
                resp.writeUInt32(UInt32(numPrompts))
                for _ in 0..<numPrompts {
                    _ = try r.readString() // prompt text
                    _ = try r.readBool()   // echo
                    resp.writeString(password)
                    promptsAnswered += 1
                }
                try await sendPacket(resp.data)
            default:
                throw SFTPError.authenticationFailed
            }
        }
    }

    private func authenticateWithPrivateKey(username: String, key: SSHPrivateKey) async throws {
        guard let sid = sessionID else { throw SFTPError.authenticationFailed }

        var candidates: [String] = []
        if key.kind == .rsa {
            let pref = key.preferredAlgorithm(serverSigAlgs: serverSigAlgs)
            candidates.append(pref)
            for fallback in ["rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"] where !candidates.contains(fallback) {
                candidates.append(fallback)
            }
        } else {
            candidates.append(key.preferredAlgorithm(serverSigAlgs: serverSigAlgs))
        }

        let pubBlob = key.publicKeyWireBlob
        for alg in candidates {
            // Send signed publickey request directly (RFC 4252 §7 allows direct signature without probe RTT!)
            var signable = SSHWriter(capacity: sid.count + pubBlob.count + 128)
            signable.writeDataString(sid)
            signable.writeByte(Self.msgUserAuthRequest)
            signable.writeString(username)
            signable.writeString("ssh-connection")
            signable.writeString("publickey")
            signable.writeBool(true)
            signable.writeString(alg)
            signable.writeDataString(pubBlob)

            let sigBlob = try key.sign(payload: signable.data, algorithm: alg)

            var req = SSHWriter(capacity: pubBlob.count + sigBlob.count + 128)
            req.writeByte(Self.msgUserAuthRequest)
            req.writeString(username)
            req.writeString("ssh-connection")
            req.writeString("publickey")
            req.writeBool(true)
            req.writeString(alg)
            req.writeDataString(pubBlob)
            req.writeDataString(sigBlob)
            try await sendPacket(req.data)

            while true {
                let pkt = try await readNextControlPacket()
                guard let msg = pkt.first else { continue }
                if msg == Self.msgUserAuthSuccess {
                    return
                }
                if msg == Self.msgUserAuthBanner {
                    continue
                }
                if msg == Self.msgUserAuthFailure {
                    break // Try next RSA hash algorithm if available
                }
                throw SFTPError.authenticationFailed
            }
        }
        throw SFTPError.authenticationFailed
    }

    // MARK: - Channel Open & SFTP Subsystem

    private func openSFTPChannel() async throws {
        var open = SSHWriter(capacity: 48)
        open.writeByte(Self.msgChannelOpen)
        open.writeString("session")
        open.writeUInt32(localChannelID)
        open.writeUInt32(Self.initialLocalWindow)
        open.writeUInt32(Self.localMaxPacketSize)
        try await sendPacket(open.data)

        while true {
            let pkt = try await readNextControlPacket()
            guard let msg = pkt.first else { continue }
            if msg == Self.msgChannelOpenConfirm {
                var r = SSHReader(data: pkt)
                _ = try r.readByte()
                let recipient = try r.readUInt32()
                guard recipient == localChannelID else { continue }
                self.remoteChannelID = try r.readUInt32()
                self.remoteWindowBytes = UInt64(try r.readUInt32())
                self.remoteMaxPacketSize = max(4096, Int(try r.readUInt32()))
                break
            } else if msg == Self.msgChannelOpenFailure {
                throw SFTPError.protocolError("SSH server rejected session channel open")
            }
        }

        var sub = SSHWriter(capacity: 48)
        sub.writeByte(Self.msgChannelRequest)
        sub.writeUInt32(remoteChannelID)
        sub.writeString("subsystem")
        sub.writeBool(true) // want_reply
        sub.writeString("sftp")
        try await sendPacket(sub.data)

        while true {
            let pkt = try await readNextControlPacket()
            guard let msg = pkt.first else { continue }
            if msg == Self.msgChannelSuccess {
                return
            } else if msg == Self.msgChannelFailure {
                throw SFTPError.protocolError("SSH server rejected SFTP subsystem request")
            } else if msg == Self.msgChannelWindowAdjust {
                try applyInboundWindowAdjust(pkt)
            } else if msg == Self.msgChannelData {
                try handleInboundChannelData(pkt)
            }
        }
    }

    // MARK: - Background Packet Multiplexer & Window Replenishment

    private func startBackgroundReader() {
        readerLoopTask = Task { [weak self] in
            guard let self else { return }
            await self.runBackgroundReader()
        }
    }

    private func runBackgroundReader() async {
        do {
            while !Task.isCancelled && !isClosed {
                let pkt = try await readRawTransportPacket()
                guard let msg = pkt.first else { continue }
                switch msg {
                case Self.msgChannelData:
                    try handleInboundChannelData(pkt)
                    try await replenishLocalWindowIfNeeded()
                case Self.msgChannelExtendedData:
                    // Stderr bytes still consume SSH channel receive window per RFC 4254 §5.2!
                    var r = SSHReader(data: pkt)
                    _ = try r.readByte()
                    _ = try r.readUInt32()
                    _ = try r.readUInt32()
                    let stderrBytes = try r.readDataString()
                    localWindowConsumedSinceAdjust &+= UInt32(clamping: stderrBytes.count)
                    try await replenishLocalWindowIfNeeded()
                case Self.msgChannelWindowAdjust:
                    try applyInboundWindowAdjust(pkt)
                case Self.msgKexInit:
                    try await performKeyExchange(serverKexInitPayload: pkt)
                case Self.msgGlobalRequest:
                    try await replyGlobalRequestFailureIfNeeded(pkt)
                case Self.msgIgnore, Self.msgDebug, Self.msgUnimplemented:
                    continue
                case Self.msgChannelEOF, Self.msgChannelClose, Self.msgDisconnect:
                    throw SFTPError.channelClosed
                default:
                    continue
                }
            }
        } catch {
            if terminalError == nil {
                terminalError = error
            }
            await close()
        }
    }

    private func handleInboundChannelData(_ pkt: Data) throws {
        var r = SSHReader(data: pkt)
        _ = try r.readByte()
        let recipient = try r.readUInt32()
        guard recipient == localChannelID else { return }
        let chunk = try r.readDataString()
        localWindowConsumedSinceAdjust &+= UInt32(clamping: chunk.count)
        sftpStreamBuffer.append(chunk)

        while sftpStreamBuffer.count >= 4 {
            let s = sftpStreamBuffer.startIndex
            let frameLen = Int(
                (UInt32(sftpStreamBuffer[s]) << 24) |
                (UInt32(sftpStreamBuffer[s + 1]) << 16) |
                (UInt32(sftpStreamBuffer[s + 2]) << 8) |
                UInt32(sftpStreamBuffer[s + 3])
            )
            guard frameLen >= 1, frameLen <= 33_554_432 else {
                throw SFTPError.protocolError("Invalid SFTP packet length \(frameLen)")
            }
            guard sftpStreamBuffer.count >= 4 + frameLen else { break }
            let frame = sftpStreamBuffer.subdata(in: (s + 4)..<(s + 4 + frameLen))
            sftpStreamBuffer.removeSubrange(s..<(s + 4 + frameLen))
            if sftpStreamBuffer.isEmpty {
                sftpStreamBuffer = Data()
            }

            if !sftpPacketWaiters.isEmpty {
                let waiter = sftpPacketWaiters.removeFirst()
                waiter.resume(returning: frame)
            } else {
                readySFTPPackets.append(frame)
            }
        }
    }

    private func replenishLocalWindowIfNeeded() async throws {
        guard localWindowConsumedSinceAdjust >= Self.windowRefillThreshold else { return }
        let delta = localWindowConsumedSinceAdjust
        localWindowConsumedSinceAdjust = 0
        var adj = SSHWriter(capacity: 9)
        adj.writeByte(Self.msgChannelWindowAdjust)
        adj.writeUInt32(remoteChannelID)
        adj.writeUInt32(delta)
        try await sendPacket(adj.data)
    }

    private func applyInboundWindowAdjust(_ pkt: Data) throws {
        var r = SSHReader(data: pkt)
        _ = try r.readByte()
        let recipient = try r.readUInt32()
        guard recipient == localChannelID else { return }
        let added = UInt64(try r.readUInt32())
        remoteWindowBytes &+= added
        if remoteWindowBytes > 0 && !windowWaiters.isEmpty {
            let waiters = windowWaiters
            windowWaiters.removeAll()
            for w in waiters { w.resume() }
        }
    }

    private func replyGlobalRequestFailureIfNeeded(_ pkt: Data) async throws {
        var r = SSHReader(data: pkt)
        _ = try r.readByte()
        _ = try r.readString()
        let wantReply = try r.readBool()
        if wantReply {
            try await sendPacket(Data([Self.msgRequestFailure]))
        }
    }

    // MARK: - Low-Level Packet Framing & Key Derivation

    private func sendPacket(_ payload: Data) async throws {
        await acquirePacketSendLock()
        defer { releasePacketSendLock() }

        let seq = outboundSeq
        outboundSeq &+= 1
        let encrypted = try outboundCipher.encryptPacket(payload: payload, sequenceNumber: seq)
        try await transport.send(encrypted)
    }

    private func readRawTransportPacket() async throws -> Data {
        while true {
            if let (payload, consumed) = try inboundCipher.decryptPacket(from: rawBuffer, sequenceNumber: inboundSeq) {
                inboundSeq &+= 1
                rawBuffer.removeSubrange(rawBuffer.startIndex..<(rawBuffer.startIndex + consumed))
                if rawBuffer.isEmpty { rawBuffer = Data() }
                return payload
            }
            let chunk = try await transport.receive(maxBytes: 262_144)
            if chunk.isEmpty { throw SFTPError.channelClosed }
            rawBuffer.append(chunk)
        }
    }

    private func readSpecificPacketDuringKex(expected: UInt8) async throws -> Data {
        while true {
            let pkt = try await readRawTransportPacket()
            guard let msg = pkt.first else { continue }
            if msg == expected { return pkt }
            if strictKexActive {
                throw SFTPError.protocolError("Unexpected packet \(msg) during strict KEX (expected \(expected))")
            }
            if msg == Self.msgIgnore || msg == Self.msgDebug { continue }
            if msg == Self.msgDisconnect { throw SFTPError.channelClosed }
            throw SFTPError.protocolError("Unexpected SSH message \(msg) during KEX")
        }
    }

    private func readNextControlPacket() async throws -> Data {
        while true {
            let pkt = try await readRawTransportPacket()
            guard let msg = pkt.first else { continue }
            switch msg {
            case Self.msgIgnore, Self.msgDebug, Self.msgUnimplemented:
                continue
            case Self.msgExtInfo:
                parseExtInfo(pkt)
                continue
            case Self.msgGlobalRequest:
                try await replyGlobalRequestFailureIfNeeded(pkt)
                continue
            case Self.msgKexInit:
                try await performKeyExchange(serverKexInitPayload: pkt)
                continue
            case Self.msgDisconnect:
                var r = SSHReader(data: pkt)
                _ = try? r.readByte()
                let code = (try? r.readUInt32()) ?? 0
                let desc = (try? r.readString()) ?? "SSH disconnected (\(code))"
                throw SFTPError.transportError(desc, posixCode: ECONNRESET)
            default:
                return pkt
            }
        }
    }

    private func parseExtInfo(_ pkt: Data) {
        var r = SSHReader(data: pkt)
        _ = try? r.readByte()
        guard let count = try? r.readUInt32() else { return }
        for _ in 0..<min(count, 32) {
            guard let name = try? r.readString(maxLength: 256),
                  let val = try? r.readString(maxLength: 16_384) else { break }
            if name == "server-sig-algs" {
                serverSigAlgs = val.split(separator: ",").map(String.init)
            }
        }
    }

    private static func negotiate(client: [String], server: [String]) -> String? {
        let serverSet = Set(server)
        return client.first(where: { serverSet.contains($0) })
    }

    private static func deriveKeyBytes(
        letter: UInt8,
        neededLength: Int,
        mpintK: Data,
        exchangeHash: Data,
        sessionID: Data
    ) -> Data {
        var seed = Data(capacity: mpintK.count + exchangeHash.count + sessionID.count + 1)
        seed.append(mpintK)
        seed.append(exchangeHash)
        seed.append(letter)
        seed.append(sessionID)

        var derived = Data(SHA256.hash(data: seed))
        while derived.count < neededLength {
            var next = Data(capacity: mpintK.count + exchangeHash.count + derived.count)
            next.append(mpintK)
            next.append(exchangeHash)
            next.append(derived)
            derived.append(contentsOf: SHA256.hash(data: next))
        }
        return derived.prefix(neededLength)
    }

    private static func makeCipher(
        cipherName: String,
        macName: String,
        ivLetter: UInt8,
        keyLetter: UInt8,
        macLetter: UInt8,
        mpintK: Data,
        exchangeHash: Data,
        sessionID: Data
    ) throws -> any SSHPacketCipher {
        switch cipherName {
        case "aes128-gcm@openssh.com", "aes256-gcm@openssh.com":
            let keyLen = cipherName.hasPrefix("aes256") ? 32 : 16
            let iv = deriveKeyBytes(letter: ivLetter, neededLength: 12, mpintK: mpintK, exchangeHash: exchangeHash, sessionID: sessionID)
            let key = deriveKeyBytes(letter: keyLetter, neededLength: keyLen, mpintK: mpintK, exchangeHash: exchangeHash, sessionID: sessionID)
            return try AESGCMSSHCipher(keyData: key, initialIV: iv)

        case "aes128-ctr", "aes256-ctr":
            let keyLen = cipherName.hasPrefix("aes256") ? 32 : 16
            let macAlg: AESCTRSSHCipher.MACAlgorithm
            switch macName {
            case "hmac-sha2-256-etm@openssh.com": macAlg = .hmacSHA256(etm: true)
            case "hmac-sha2-512-etm@openssh.com": macAlg = .hmacSHA512(etm: true)
            case "hmac-sha2-256":                 macAlg = .hmacSHA256(etm: false)
            case "hmac-sha2-512":                 macAlg = .hmacSHA512(etm: false)
            case "hmac-sha1":                     macAlg = .hmacSHA1(etm: false)
            default:
                throw SFTPError.keyExchangeFailed("Unsupported SSH MAC \(macName)")
            }
            let iv = deriveKeyBytes(letter: ivLetter, neededLength: 16, mpintK: mpintK, exchangeHash: exchangeHash, sessionID: sessionID)
            let key = deriveKeyBytes(letter: keyLetter, neededLength: keyLen, mpintK: mpintK, exchangeHash: exchangeHash, sessionID: sessionID)
            let macKey = deriveKeyBytes(letter: macLetter, neededLength: macAlg.keyLength, mpintK: mpintK, exchangeHash: exchangeHash, sessionID: sessionID)
            return try AESCTRSSHCipher(keyData: key, initialIV: iv, macKeyData: macKey, macAlgorithm: macAlg)

        default:
            throw SFTPError.keyExchangeFailed("Unsupported SSH cipher \(cipherName)")
        }
    }
}
