import CommonCrypto
import CryptoKit
import Foundation

extension SSHConnection {
    enum KexHashAlgorithm: Sendable {
        case sha256
        case sha384
        case sha512
        case sha1

        func hash(_ data: Data) -> Data {
            switch self {
            case .sha256: return Data(SHA256.hash(data: data))
            case .sha384: return Data(SHA384.hash(data: data))
            case .sha512: return Data(SHA512.hash(data: data))
            case .sha1:   return Data(Insecure.SHA1.hash(data: data))
            }
        }
    }

    private static let dhGexMinBits: UInt32 = 1024
    private static let dhGexPrefBits: UInt32 = 2048
    private static let dhGexMaxBits: UInt32 = 8192

    func exchangeBanners() async throws {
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

    func performKeyExchange(serverKexInitPayload existingServerKex: Data?) async throws {
        var realKexAlgs = [
            "curve25519-sha256",
            "curve25519-sha256@libssh.org",
            "ecdh-sha2-nistp256",
            "ecdh-sha2-nistp384",
            "ecdh-sha2-nistp521",
            "diffie-hellman-group16-sha512",
            "diffie-hellman-group14-sha256",
        ]
        if allowLegacyAlgorithms {
            realKexAlgs.append(contentsOf: [
                "diffie-hellman-group-exchange-sha256",
                "diffie-hellman-group14-sha1",
                "diffie-hellman-group-exchange-sha1",
                "diffie-hellman-group1-sha1",
            ])
        }

        var kexList = realKexAlgs
        if !initialKexDone {
            kexList.append(contentsOf: ["ext-info-c", "kex-strict-c-v00@openssh.com"])
        }

        var hostKeyAlgs = [
            "ssh-ed25519",
            "ecdsa-sha2-nistp256",
            "ecdsa-sha2-nistp384",
            "ecdsa-sha2-nistp521",
            "rsa-sha2-512",
            "rsa-sha2-256",
        ]
        if allowLegacyAlgorithms {
            hostKeyAlgs.append(contentsOf: ["ssh-rsa", "ssh-dss"])
        }

        var ciphers: [String]
        switch cipherPreference {
        case .automatic:
            ciphers = [
                "aes128-gcm@openssh.com",
                "aes256-gcm@openssh.com",
                "aes128-ctr",
                "aes192-ctr",
                "aes256-ctr",
            ]
        case .preferAESCTR:
            ciphers = [
                "aes128-ctr",
                "aes192-ctr",
                "aes256-ctr",
                "aes128-gcm@openssh.com",
                "aes256-gcm@openssh.com",
            ]
        }
        if allowLegacyAlgorithms {
            ciphers.append(contentsOf: ["aes256-cbc", "aes192-cbc", "aes128-cbc", "3des-cbc"])
        }

        var macs = [
            "hmac-sha2-256-etm@openssh.com",
            "hmac-sha2-512-etm@openssh.com",
            "hmac-sha2-256",
            "hmac-sha2-512",
        ]
        if allowLegacyAlgorithms {
            macs.append(contentsOf: ["hmac-sha1-etm@openssh.com", "hmac-sha1"])
        }
        let compression = ["none"]

        var kw = SSHWriter(capacity: 640)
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
        kw.writeBool(false)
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
        _ = try sr.readByte()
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

        guard let chosenKex = Self.negotiate(client: realKexAlgs, server: sKex),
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
            _ = try await readRawTransportPacket()
        }

        let kexHashAlg = try Self.hashAlgorithm(forKex: chosenKex)
        let kexResult = try await executeKeyAgreement(
            chosenKex: chosenKex,
            hashAlgorithm: kexHashAlg,
            clientKexPayload: clientKexPayload,
            serverKexPayload: serverKexPayload
        )

        if sessionID == nil {
            sessionID = kexResult.exchangeHash
        }
        guard let sid = sessionID else {
            throw SFTPError.keyExchangeFailed("Missing SSH session ID")
        }

        // Verify signature algorithm matches negotiated host key algorithm (prevents downgrade)
        var sigReader = SSHReader(data: kexResult.exchangeSigBlob)
        let actualSigAlg = try sigReader.readString(maxLength: 128)
        let hostPublicKey = try SSHHostPublicKey(rawWireBytes: kexResult.hostKeyBlob)
        guard actualSigAlg == chosenHostKey,
              try hostPublicKey.verify(signatureBlob: kexResult.exchangeSigBlob, over: kexResult.exchangeHash) else {
            hostKeyVerificationFailed = true
            throw SFTPError.keyExchangeFailed("SSH server host key signature verification failed")
        }
        do {
            try hostKeyValidator(hostPublicKey)
        } catch {
            hostKeyVerificationFailed = true
            throw error
        }

        try await sendPacket(Data([Self.msgNewKeys]))
        if strictKexActive {
            outboundSeq = 0
        }
        _ = try await readSpecificPacketDuringKex(expected: Self.msgNewKeys)
        if strictKexActive {
            inboundSeq = 0
        }

        self.outboundCipher = try Self.makeCipher(
            operation: CCOperation(kCCEncrypt),
            cipherName: chosenCipherC2S,
            macName: chosenMacC2S,
            ivLetter: 0x41, // 'A'
            keyLetter: 0x43, // 'C'
            macLetter: 0x45, // 'E'
            hashAlgorithm: kexHashAlg,
            mpintK: kexResult.mpintK,
            exchangeHash: kexResult.exchangeHash,
            sessionID: sid
        )
        self.inboundCipher = try Self.makeCipher(
            operation: CCOperation(kCCDecrypt),
            cipherName: chosenCipherS2C,
            macName: chosenMacS2C,
            ivLetter: 0x42, // 'B'
            keyLetter: 0x44, // 'D'
            macLetter: 0x46, // 'F'
            hashAlgorithm: kexHashAlg,
            mpintK: kexResult.mpintK,
            exchangeHash: kexResult.exchangeHash,
            sessionID: sid
        )
        self.negotiatedAlgorithms = SSHNegotiatedAlgorithms(
            kex: chosenKex,
            hostKey: chosenHostKey,
            cipherClientToServer: chosenCipherC2S,
            cipherServerToClient: chosenCipherS2C,
            macClientToServer: chosenMacC2S,
            macServerToClient: chosenMacS2C,
            usedLegacyFallback: usedLegacyFallback
        )
    }

    private struct KexAgreementOutput {
        let hostKeyBlob: Data
        let exchangeSigBlob: Data
        let mpintK: Data
        let exchangeHash: Data
    }

    private func executeKeyAgreement(
        chosenKex: String,
        hashAlgorithm: KexHashAlgorithm,
        clientKexPayload: Data,
        serverKexPayload: Data
    ) async throws -> KexAgreementOutput {
        switch chosenKex {
        case "curve25519-sha256", "curve25519-sha256@libssh.org",
             "ecdh-sha2-nistp256", "ecdh-sha2-nistp384", "ecdh-sha2-nistp521":
            return try await executeECDH(
                chosenKex: chosenKex,
                hashAlgorithm: hashAlgorithm,
                clientKexPayload: clientKexPayload,
                serverKexPayload: serverKexPayload
            )

        case "diffie-hellman-group16-sha512":
            return try await executeFixedGroupDH(
                prime: SSHModMath.group16Prime,
                exponentByteCount: 64,
                hashAlgorithm: hashAlgorithm,
                clientKexPayload: clientKexPayload,
                serverKexPayload: serverKexPayload
            )

        case "diffie-hellman-group14-sha256", "diffie-hellman-group14-sha1":
            return try await executeFixedGroupDH(
                prime: SSHModMath.group14Prime,
                exponentByteCount: 32,
                hashAlgorithm: hashAlgorithm,
                clientKexPayload: clientKexPayload,
                serverKexPayload: serverKexPayload
            )

        case "diffie-hellman-group1-sha1":
            return try await executeFixedGroupDH(
                prime: SSHModMath.group1Prime,
                exponentByteCount: 32,
                hashAlgorithm: hashAlgorithm,
                clientKexPayload: clientKexPayload,
                serverKexPayload: serverKexPayload
            )

        case "diffie-hellman-group-exchange-sha256", "diffie-hellman-group-exchange-sha1":
            return try await executeGroupExchangeDH(
                hashAlgorithm: hashAlgorithm,
                clientKexPayload: clientKexPayload,
                serverKexPayload: serverKexPayload
            )

        default:
            throw SFTPError.keyExchangeFailed("Unsupported SSH KEX method \(chosenKex)")
        }
    }

    private func executeECDH(
        chosenKex: String,
        hashAlgorithm: KexHashAlgorithm,
        clientKexPayload: Data,
        serverKexPayload: Data
    ) async throws -> KexAgreementOutput {
        let clientPubBytes: Data
        let computeSharedSecret: (Data) throws -> Data

        switch chosenKex {
        case "ecdh-sha2-nistp256":
            let priv = P256.KeyAgreement.PrivateKey()
            clientPubBytes = priv.publicKey.x963Representation
            computeSharedSecret = { serverBytes in
                let sPub = try P256.KeyAgreement.PublicKey(x963Representation: serverBytes)
                let secret = try priv.sharedSecretFromKeyAgreement(with: sPub)
                return secret.withUnsafeBytes { Data($0) }
            }
        case "ecdh-sha2-nistp384":
            let priv = P384.KeyAgreement.PrivateKey()
            clientPubBytes = priv.publicKey.x963Representation
            computeSharedSecret = { serverBytes in
                let sPub = try P384.KeyAgreement.PublicKey(x963Representation: serverBytes)
                let secret = try priv.sharedSecretFromKeyAgreement(with: sPub)
                return secret.withUnsafeBytes { Data($0) }
            }
        case "ecdh-sha2-nistp521":
            let priv = P521.KeyAgreement.PrivateKey()
            clientPubBytes = priv.publicKey.x963Representation
            computeSharedSecret = { serverBytes in
                let sPub = try P521.KeyAgreement.PublicKey(x963Representation: serverBytes)
                let secret = try priv.sharedSecretFromKeyAgreement(with: sPub)
                return secret.withUnsafeBytes { Data($0) }
            }
        default:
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
        initPkt.writeByte(Self.msgKexDHInit)
        initPkt.writeDataString(clientPubBytes)
        try await sendPacket(initPkt.data)

        let replyPayload = try await readSpecificPacketDuringKex(expected: Self.msgKexDHReply)
        var rr = SSHReader(data: replyPayload)
        _ = try rr.readByte()
        let hostKeyBlob = try rr.readDataString(maxLength: 32_768)
        let serverPubBytes = try rr.readDataString(maxLength: 512)
        let exchangeSigBlob = try rr.readDataString(maxLength: 32_768)

        let sharedSecretRaw = try computeSharedSecret(serverPubBytes)
        var mpintKWriter = SSHWriter(capacity: sharedSecretRaw.count + 8)
        mpintKWriter.writeMPInt(sharedSecretRaw)
        let mpintK = mpintKWriter.data

        var hw = SSHWriter(capacity: clientKexPayload.count + serverKexPayload.count + hostKeyBlob.count + 256)
        hw.writeString(Self.clientBanner)
        hw.writeString(serverBanner)
        hw.writeDataString(clientKexPayload)
        hw.writeDataString(serverKexPayload)
        hw.writeDataString(hostKeyBlob)
        hw.writeDataString(clientPubBytes)
        hw.writeDataString(serverPubBytes)
        hw.writeRawBytes(mpintK)

        return KexAgreementOutput(
            hostKeyBlob: hostKeyBlob,
            exchangeSigBlob: exchangeSigBlob,
            mpintK: mpintK,
            exchangeHash: hashAlgorithm.hash(hw.data)
        )
    }

    private func executeFixedGroupDH(
        prime: SSHModMath.BigUInt,
        exponentByteCount: Int,
        hashAlgorithm: KexHashAlgorithm,
        clientKexPayload: Data,
        serverKexPayload: Data
    ) async throws -> KexAgreementOutput {
        let (privX, publicE) = try SSHModMath.generateDHKeyPair(
            p: prime,
            g: .two,
            exponentByteCount: exponentByteCount
        )

        var initPkt = SSHWriter(capacity: 12 + publicE.count)
        initPkt.writeByte(Self.msgKexDHInit)
        initPkt.writeMPInt(publicE)
        try await sendPacket(initPkt.data)

        let replyPayload = try await readSpecificPacketDuringKex(expected: Self.msgKexDHReply)
        var rr = SSHReader(data: replyPayload)
        _ = try rr.readByte()
        let hostKeyBlob = try rr.readDataString(maxLength: 32_768)
        let serverFBytes = try rr.readPositiveMPInt(maxLength: 2048)
        let exchangeSigBlob = try rr.readDataString(maxLength: 32_768)

        let sharedSecretRaw = try SSHModMath.computeDHSharedSecret(
            serverFBytes: serverFBytes,
            privateExponent: privX,
            p: prime
        )
        var mpintKWriter = SSHWriter(capacity: sharedSecretRaw.count + 8)
        mpintKWriter.writeMPInt(sharedSecretRaw)
        let mpintK = mpintKWriter.data

        // RFC 4253 §8: H = hash(V_C || V_S || I_C || I_S || K_S || mpint e || mpint f || mpint K)
        var hw = SSHWriter(capacity: clientKexPayload.count + serverKexPayload.count + hostKeyBlob.count + publicE.count + serverFBytes.count + 256)
        hw.writeString(Self.clientBanner)
        hw.writeString(serverBanner)
        hw.writeDataString(clientKexPayload)
        hw.writeDataString(serverKexPayload)
        hw.writeDataString(hostKeyBlob)
        hw.writeMPInt(publicE)
        hw.writeMPInt(serverFBytes)
        hw.writeRawBytes(mpintK)

        return KexAgreementOutput(
            hostKeyBlob: hostKeyBlob,
            exchangeSigBlob: exchangeSigBlob,
            mpintK: mpintK,
            exchangeHash: hashAlgorithm.hash(hw.data)
        )
    }

    private func executeGroupExchangeDH(
        hashAlgorithm: KexHashAlgorithm,
        clientKexPayload: Data,
        serverKexPayload: Data
    ) async throws -> KexAgreementOutput {
        var req = SSHWriter(capacity: 16)
        req.writeByte(Self.msgKexDHGexRequest)
        req.writeUInt32(Self.dhGexMinBits)
        req.writeUInt32(Self.dhGexPrefBits)
        req.writeUInt32(Self.dhGexMaxBits)
        try await sendPacket(req.data)

        let groupPayload = try await readSpecificPacketDuringKex(expected: Self.msgKexDHReply) // 31 == GEX_GROUP
        var gr = SSHReader(data: groupPayload)
        _ = try gr.readByte()
        let pBytes = try gr.readPositiveMPInt(maxLength: 1024)
        let gBytes = try gr.readPositiveMPInt(maxLength: 1024)
        let prime = SSHModMath.BigUInt(bigEndianBytes: pBytes)
        let generator = SSHModMath.BigUInt(bigEndianBytes: gBytes)

        let expBytes = prime.bitLength >= 4096 ? 64 : 32
        let (privX, publicE) = try SSHModMath.generateDHKeyPair(
            p: prime,
            g: generator,
            exponentByteCount: expBytes
        )

        var initPkt = SSHWriter(capacity: 12 + publicE.count)
        initPkt.writeByte(Self.msgKexDHGexInit)
        initPkt.writeMPInt(publicE)
        try await sendPacket(initPkt.data)

        let replyPayload = try await readSpecificPacketDuringKex(expected: Self.msgKexDHGexReply)
        var rr = SSHReader(data: replyPayload)
        _ = try rr.readByte()
        let hostKeyBlob = try rr.readDataString(maxLength: 32_768)
        let serverFBytes = try rr.readPositiveMPInt(maxLength: 1024)
        let exchangeSigBlob = try rr.readDataString(maxLength: 32_768)

        let sharedSecretRaw = try SSHModMath.computeDHSharedSecret(
            serverFBytes: serverFBytes,
            privateExponent: privX,
            p: prime
        )
        var mpintKWriter = SSHWriter(capacity: sharedSecretRaw.count + 8)
        mpintKWriter.writeMPInt(sharedSecretRaw)
        let mpintK = mpintKWriter.data

        // RFC 4419 §3: H = hash(V_C || V_S || I_C || I_S || K_S || min || n || max || p || g || e || f || K)
        var hw = SSHWriter(capacity: clientKexPayload.count + serverKexPayload.count + hostKeyBlob.count + pBytes.count + 512)
        hw.writeString(Self.clientBanner)
        hw.writeString(serverBanner)
        hw.writeDataString(clientKexPayload)
        hw.writeDataString(serverKexPayload)
        hw.writeDataString(hostKeyBlob)
        hw.writeUInt32(Self.dhGexMinBits)
        hw.writeUInt32(Self.dhGexPrefBits)
        hw.writeUInt32(Self.dhGexMaxBits)
        hw.writeMPInt(pBytes)
        hw.writeMPInt(gBytes)
        hw.writeMPInt(publicE)
        hw.writeMPInt(serverFBytes)
        hw.writeRawBytes(mpintK)

        return KexAgreementOutput(
            hostKeyBlob: hostKeyBlob,
            exchangeSigBlob: exchangeSigBlob,
            mpintK: mpintK,
            exchangeHash: hashAlgorithm.hash(hw.data)
        )
    }

    private static func hashAlgorithm(forKex kex: String) throws -> KexHashAlgorithm {
        switch kex {
        case "curve25519-sha256", "curve25519-sha256@libssh.org",
             "ecdh-sha2-nistp256", "diffie-hellman-group14-sha256",
             "diffie-hellman-group-exchange-sha256":
            return .sha256
        case "ecdh-sha2-nistp384":
            return .sha384
        case "ecdh-sha2-nistp521", "diffie-hellman-group16-sha512":
            return .sha512
        case "diffie-hellman-group14-sha1", "diffie-hellman-group1-sha1",
             "diffie-hellman-group-exchange-sha1":
            return .sha1
        default:
            throw SFTPError.keyExchangeFailed("Unknown hash algorithm for KEX \(kex)")
        }
    }

    private static func negotiate(client: [String], server: [String]) -> String? {
        let serverSet = Set(server)
        return client.first(where: { serverSet.contains($0) })
    }

    private static func deriveKeyBytes(
        letter: UInt8,
        neededLength: Int,
        hashAlgorithm: KexHashAlgorithm,
        mpintK: Data,
        exchangeHash: Data,
        sessionID: Data
    ) -> Data {
        var seed = Data(capacity: mpintK.count + exchangeHash.count + sessionID.count + 1)
        seed.append(mpintK)
        seed.append(exchangeHash)
        seed.append(letter)
        seed.append(sessionID)

        var derived = hashAlgorithm.hash(seed)
        while derived.count < neededLength {
            var next = Data(capacity: mpintK.count + exchangeHash.count + derived.count)
            next.append(mpintK)
            next.append(exchangeHash)
            next.append(derived)
            derived.append(hashAlgorithm.hash(next))
        }
        return derived.prefix(neededLength)
    }

    private static func resolveMACAlgorithm(_ macName: String) throws -> AESCTRSSHCipher.MACAlgorithm {
        switch macName {
        case "hmac-sha2-256-etm@openssh.com": return .hmacSHA256(etm: true)
        case "hmac-sha2-512-etm@openssh.com": return .hmacSHA512(etm: true)
        case "hmac-sha1-etm@openssh.com":     return .hmacSHA1(etm: true)
        case "hmac-sha2-256":                 return .hmacSHA256(etm: false)
        case "hmac-sha2-512":                 return .hmacSHA512(etm: false)
        case "hmac-sha1":                     return .hmacSHA1(etm: false)
        default:
            throw SFTPError.keyExchangeFailed("Unsupported SSH MAC \(macName)")
        }
    }

    private static func makeCipher(
        operation: CCOperation,
        cipherName: String,
        macName: String,
        ivLetter: UInt8,
        keyLetter: UInt8,
        macLetter: UInt8,
        hashAlgorithm: KexHashAlgorithm,
        mpintK: Data,
        exchangeHash: Data,
        sessionID: Data
    ) throws -> any SSHPacketCipher {
        switch cipherName {
        case "aes128-gcm@openssh.com", "aes256-gcm@openssh.com":
            let keyLen = cipherName.hasPrefix("aes256") ? 32 : 16
            let iv = deriveKeyBytes(letter: ivLetter, neededLength: 12, hashAlgorithm: hashAlgorithm, mpintK: mpintK, exchangeHash: exchangeHash, sessionID: sessionID)
            let key = deriveKeyBytes(letter: keyLetter, neededLength: keyLen, hashAlgorithm: hashAlgorithm, mpintK: mpintK, exchangeHash: exchangeHash, sessionID: sessionID)
            return try AESGCMSSHCipher(keyData: key, initialIV: iv)

        case "aes128-ctr", "aes192-ctr", "aes256-ctr":
            let keyLen: Int
            if cipherName.hasPrefix("aes256") {
                keyLen = 32
            } else if cipherName.hasPrefix("aes192") {
                keyLen = 24
            } else {
                keyLen = 16
            }
            let macAlg = try resolveMACAlgorithm(macName)
            let iv = deriveKeyBytes(letter: ivLetter, neededLength: 16, hashAlgorithm: hashAlgorithm, mpintK: mpintK, exchangeHash: exchangeHash, sessionID: sessionID)
            let key = deriveKeyBytes(letter: keyLetter, neededLength: keyLen, hashAlgorithm: hashAlgorithm, mpintK: mpintK, exchangeHash: exchangeHash, sessionID: sessionID)
            let macKey = deriveKeyBytes(letter: macLetter, neededLength: macAlg.keyLength, hashAlgorithm: hashAlgorithm, mpintK: mpintK, exchangeHash: exchangeHash, sessionID: sessionID)
            return try AESCTRSSHCipher(keyData: key, initialIV: iv, macKeyData: macKey, macAlgorithm: macAlg)

        case "aes128-cbc", "aes192-cbc", "aes256-cbc", "3des-cbc":
            let cbcKind: CBCSSHCipher.CipherKind
            switch cipherName {
            case "aes128-cbc": cbcKind = .aes128
            case "aes192-cbc": cbcKind = .aes192
            case "aes256-cbc": cbcKind = .aes256
            default:           cbcKind = .tripleDES
            }
            let macAlg = try resolveMACAlgorithm(macName)
            let iv = deriveKeyBytes(letter: ivLetter, neededLength: cbcKind.blockSize, hashAlgorithm: hashAlgorithm, mpintK: mpintK, exchangeHash: exchangeHash, sessionID: sessionID)
            let key = deriveKeyBytes(letter: keyLetter, neededLength: cbcKind.keyLength, hashAlgorithm: hashAlgorithm, mpintK: mpintK, exchangeHash: exchangeHash, sessionID: sessionID)
            let macKey = deriveKeyBytes(letter: macLetter, neededLength: macAlg.keyLength, hashAlgorithm: hashAlgorithm, mpintK: mpintK, exchangeHash: exchangeHash, sessionID: sessionID)
            return try CBCSSHCipher(
                operation: operation,
                kind: cbcKind,
                keyData: key,
                initialIV: iv,
                macKeyData: macKey,
                macAlgorithm: macAlg
            )

        default:
            throw SFTPError.keyExchangeFailed("Unsupported SSH cipher \(cipherName)")
        }
    }
}
