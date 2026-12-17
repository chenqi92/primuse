import CommonCrypto
import CryptoKit
import Foundation

/// Stateful SSH binary packet cipher (inbound or outbound direction).
protocol SSHPacketCipher: AnyObject {
    func encryptPacket(payload: Data, sequenceNumber: UInt32) throws -> Data
    /// Attempts to decrypt one complete SSH packet from `buffer` (advancing `consumedBytes` on success, or returning `nil` if more bytes are needed).
    func decryptPacket(from buffer: Data, sequenceNumber: UInt32) throws -> (payload: Data, consumed: Int)?
}

/// Unencrypted RFC 4253 binary packet framing used prior to `SSH_MSG_NEWKEYS`.
final class PlaintextSSHCipher: SSHPacketCipher {
    private static let maxPacketLength = 35_000_000

    func encryptPacket(payload: Data, sequenceNumber: UInt32) throws -> Data {
        _ = sequenceNumber
        let blockSize = 8
        let unpadded = 4 + 1 + payload.count
        var padLen = blockSize - (unpadded % blockSize)
        if padLen < 4 { padLen += blockSize }

        let packetLen = UInt32(1 + payload.count + padLen)
        var out = SSHWriter(capacity: 4 + Int(packetLen))
        out.writeUInt32(packetLen)
        out.writeByte(UInt8(padLen))
        out.writeRawBytes(payload)
        out.writeRawBytes(Self.randomBytes(count: padLen))
        return out.data
    }

    func decryptPacket(from buffer: Data, sequenceNumber: UInt32) throws -> (payload: Data, consumed: Int)? {
        _ = sequenceNumber
        guard buffer.count >= 8 else { return nil }
        let s = buffer.startIndex
        let packetLen = Int(
            (UInt32(buffer[s]) << 24) |
            (UInt32(buffer[s + 1]) << 16) |
            (UInt32(buffer[s + 2]) << 8) |
            UInt32(buffer[s + 3])
        )
        guard packetLen >= 5, packetLen <= Self.maxPacketLength else {
            throw SFTPError.protocolError("Invalid plaintext SSH packet length \(packetLen)")
        }
        let total = 4 + packetLen
        guard buffer.count >= total else { return nil }
        let padLen = Int(buffer[s + 4])
        let payloadLen = packetLen - 1 - padLen
        guard padLen >= 4, payloadLen >= 0 else {
            throw SFTPError.protocolError("Invalid plaintext SSH padding length \(padLen)")
        }
        let payload = buffer.subdata(in: (s + 5)..<(s + 5 + payloadLen))
        return (payload, total)
    }

    static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        var rng = SystemRandomNumberGenerator()
        for i in 0..<count {
            bytes[i] = UInt8.random(in: 0...255, using: &rng)
        }
        return Data(bytes)
    }
}

/// OpenSSH `aes128-gcm@openssh.com` / `aes256-gcm@openssh.com` AEAD transport cipher (RFC 5647 + OpenSSH PROTOCOL §1.6).
final class AESGCMSSHCipher: SSHPacketCipher {
    private static let blockSize = 16
    private static let tagLength = 16
    private static let maxPacketLength = 35_000_000

    private let key: SymmetricKey
    private let fixedIVPrefix: Data // 4 bytes
    private var invocationCounter: UInt64

    init(keyData: Data, initialIV: Data) throws {
        guard (keyData.count == 16 || keyData.count == 32), initialIV.count >= 12 else {
            throw SFTPError.keyExchangeFailed("Invalid AES-GCM key/IV lengths")
        }
        self.key = SymmetricKey(data: keyData)
        self.fixedIVPrefix = initialIV.prefix(4)
        var r = SSHReader(data: initialIV.subdata(in: (initialIV.startIndex + 4)..<(initialIV.startIndex + 12)))
        self.invocationCounter = try r.readUInt64()
    }

    private func nextNonce() throws -> AES.GCM.Nonce {
        var w = SSHWriter(capacity: 12)
        w.writeRawBytes(fixedIVPrefix)
        w.writeUInt64(invocationCounter)
        invocationCounter &+= 1
        return try AES.GCM.Nonce(data: w.data)
    }

    func encryptPacket(payload: Data, sequenceNumber: UInt32) throws -> Data {
        _ = sequenceNumber
        // OpenSSH AES-GCM leaves 4-byte packet_length unencrypted as AAD; (1 + payload + pad) must be a multiple of 16.
        let innerUnpadded = 1 + payload.count
        var padLen = Self.blockSize - (innerUnpadded % Self.blockSize)
        if padLen < 4 { padLen += Self.blockSize }

        let packetLen = UInt32(innerUnpadded + padLen)
        var aadWriter = SSHWriter(capacity: 4)
        aadWriter.writeUInt32(packetLen)
        let aad = aadWriter.data

        var plain = Data(capacity: Int(packetLen))
        plain.append(UInt8(padLen))
        plain.append(payload)
        plain.append(PlaintextSSHCipher.randomBytes(count: padLen))

        let sealed = try AES.GCM.seal(plain, using: key, nonce: try nextNonce(), authenticating: aad)
        var out = Data(capacity: 4 + sealed.ciphertext.count + Self.tagLength)
        out.append(aad)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    func decryptPacket(from buffer: Data, sequenceNumber: UInt32) throws -> (payload: Data, consumed: Int)? {
        _ = sequenceNumber
        guard buffer.count >= 4 + Self.blockSize + Self.tagLength else { return nil }
        let s = buffer.startIndex
        let packetLen = Int(
            (UInt32(buffer[s]) << 24) |
            (UInt32(buffer[s + 1]) << 16) |
            (UInt32(buffer[s + 2]) << 8) |
            UInt32(buffer[s + 3])
        )
        guard packetLen >= Self.blockSize,
              packetLen <= Self.maxPacketLength,
              packetLen % Self.blockSize == 0 else {
            throw SFTPError.protocolError("Invalid AES-GCM SSH packet length \(packetLen)")
        }
        let total = 4 + packetLen + Self.tagLength
        guard buffer.count >= total else { return nil }

        let aad = buffer.subdata(in: s..<(s + 4))
        let ciphertext = buffer.subdata(in: (s + 4)..<(s + 4 + packetLen))
        let tag = buffer.subdata(in: (s + 4 + packetLen)..<(s + total))
        let box = try AES.GCM.SealedBox(nonce: try nextNonce(), ciphertext: ciphertext, tag: tag)
        let plain: Data
        do {
            plain = try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw SFTPError.protocolError("SSH AES-GCM authentication tag verification failed")
        }
        let padLen = Int(plain[plain.startIndex])
        let payloadLen = packetLen - 1 - padLen
        guard padLen >= 4, payloadLen >= 0 else {
            throw SFTPError.protocolError("Invalid decrypted AES-GCM padding length \(padLen)")
        }
        let payload = plain.subdata(in: (plain.startIndex + 1)..<(plain.startIndex + 1 + payloadLen))
        return (payload, total)
    }
}

/// RFC 4344 `aes128-ctr` / `aes256-ctr` + HMAC (`hmac-sha2-256-etm@openssh.com`, `hmac-sha2-512-etm@openssh.com`,
/// `hmac-sha2-256`, `hmac-sha2-512`, `hmac-sha1`) transport cipher for Dropbear, Synology, QNAP, and OpenSSH.
final class AESCTRSSHCipher: SSHPacketCipher {
    enum MACAlgorithm: Sendable {
        case hmacSHA256(etm: Bool)
        case hmacSHA512(etm: Bool)
        case hmacSHA1(etm: Bool)

        var keyLength: Int {
            switch self {
            case .hmacSHA256: return 32
            case .hmacSHA512: return 64
            case .hmacSHA1: return 20
            }
        }

        var tagLength: Int { keyLength }

        var isEtM: Bool {
            switch self {
            case .hmacSHA256(let etm), .hmacSHA512(let etm), .hmacSHA1(let etm):
                return etm
            }
        }
    }

    private static let blockSize = 16
    private static let maxPacketLength = 35_000_000

    private let aesECB: AESBlockContext
    private var counterHi: UInt64
    private var counterLo: UInt64
    private let macAlgorithm: MACAlgorithm
    private let macKey: SymmetricKey

    // Cached decrypted first 16-byte block in non-EtM mode while waiting for full packet arrival
    private var cachedFirstBlock: Data?

    init(keyData: Data, initialIV: Data, macKeyData: Data, macAlgorithm: MACAlgorithm) throws {
        guard (keyData.count == 16 || keyData.count == 24 || keyData.count == 32),
              initialIV.count >= 16,
              macKeyData.count >= macAlgorithm.keyLength else {
            throw SFTPError.keyExchangeFailed("Invalid AES-CTR / HMAC key lengths")
        }
        self.aesECB = try AESBlockContext(key: keyData)
        var r = SSHReader(data: initialIV.prefix(16))
        self.counterHi = try r.readUInt64()
        self.counterLo = try r.readUInt64()
        self.macAlgorithm = macAlgorithm
        self.macKey = SymmetricKey(data: macKeyData.prefix(macAlgorithm.keyLength))
    }

    private func applyCTR(_ input: Data) throws -> Data {
        guard !input.isEmpty, input.count % Self.blockSize == 0 else {
            throw SFTPError.protocolError("AES-CTR input must be non-empty multiple of 16 bytes")
        }
        let blocks = input.count / Self.blockSize
        var counterBuf = [UInt8](repeating: 0, count: input.count)
        for b in 0..<blocks {
            let base = b * 16
            var hiBE = counterHi.bigEndian
            var loBE = counterLo.bigEndian
            withUnsafeBytes(of: &hiBE) { src in
                for k in 0..<8 { counterBuf[base + k] = src[k] }
            }
            withUnsafeBytes(of: &loBE) { src in
                for k in 0..<8 { counterBuf[base + 8 + k] = src[k] }
            }
            // Full 128-bit big-endian increment per RFC 4344 §4
            counterLo &+= 1
            if counterLo == 0 {
                counterHi &+= 1
            }
        }
        var keystream = try aesECB.encryptBlocks(counterBuf)
        let inBytes = Array(input)
        for i in 0..<keystream.count {
            keystream[i] ^= inBytes[i]
        }
        return Data(keystream)
    }

    private func computeMAC(sequenceNumber: UInt32, body: Data) -> Data {
        var msg = Data(capacity: 4 + body.count)
        var seqBE = sequenceNumber.bigEndian
        withUnsafeBytes(of: &seqBE) { msg.append(contentsOf: $0) }
        msg.append(body)

        switch macAlgorithm {
        case .hmacSHA256:
            return Data(HMAC<SHA256>.authenticationCode(for: msg, using: macKey))
        case .hmacSHA512:
            return Data(HMAC<SHA512>.authenticationCode(for: msg, using: macKey))
        case .hmacSHA1:
            return Data(HMAC<Insecure.SHA1>.authenticationCode(for: msg, using: macKey))
        }
    }

    private static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) {
            diff |= (x ^ y)
        }
        return diff == 0
    }

    func encryptPacket(payload: Data, sequenceNumber: UInt32) throws -> Data {
        if macAlgorithm.isEtM {
            let inner = 1 + payload.count
            var padLen = Self.blockSize - (inner % Self.blockSize)
            if padLen < 4 { padLen += Self.blockSize }
            let packetLen = UInt32(inner + padLen)

            var plainInner = Data(capacity: Int(packetLen))
            plainInner.append(UInt8(padLen))
            plainInner.append(payload)
            plainInner.append(PlaintextSSHCipher.randomBytes(count: padLen))

            let cipherInner = try applyCTR(plainInner)
            var lenAndCipher = Data(capacity: 4 + cipherInner.count)
            var lenBE = packetLen.bigEndian
            withUnsafeBytes(of: &lenBE) { lenAndCipher.append(contentsOf: $0) }
            lenAndCipher.append(cipherInner)

            let mac = computeMAC(sequenceNumber: sequenceNumber, body: lenAndCipher)
            lenAndCipher.append(mac)
            return lenAndCipher
        } else {
            let unpadded = 4 + 1 + payload.count
            var padLen = Self.blockSize - (unpadded % Self.blockSize)
            if padLen < 4 { padLen += Self.blockSize }
            let packetLen = UInt32(1 + payload.count + padLen)

            var plain = SSHWriter(capacity: 4 + Int(packetLen))
            plain.writeUInt32(packetLen)
            plain.writeByte(UInt8(padLen))
            plain.writeRawBytes(payload)
            plain.writeRawBytes(PlaintextSSHCipher.randomBytes(count: padLen))

            let mac = computeMAC(sequenceNumber: sequenceNumber, body: plain.data)
            var encrypted = try applyCTR(plain.data)
            encrypted.append(mac)
            return encrypted
        }
    }

    func decryptPacket(from buffer: Data, sequenceNumber: UInt32) throws -> (payload: Data, consumed: Int)? {
        let macLen = macAlgorithm.tagLength
        let s = buffer.startIndex

        if macAlgorithm.isEtM {
            guard buffer.count >= 4 + Self.blockSize + macLen else { return nil }
            let packetLen = Int(
                (UInt32(buffer[s]) << 24) |
                (UInt32(buffer[s + 1]) << 16) |
                (UInt32(buffer[s + 2]) << 8) |
                UInt32(buffer[s + 3])
            )
            guard packetLen >= Self.blockSize,
                  packetLen <= Self.maxPacketLength,
                  packetLen % Self.blockSize == 0 else {
                throw SFTPError.protocolError("Invalid EtM SSH packet length \(packetLen)")
            }
            let total = 4 + packetLen + macLen
            guard buffer.count >= total else { return nil }

            let lenAndCipher = buffer.subdata(in: s..<(s + 4 + packetLen))
            let receivedMAC = buffer.subdata(in: (s + 4 + packetLen)..<(s + total))
            let expectedMAC = computeMAC(sequenceNumber: sequenceNumber, body: lenAndCipher)
            guard Self.constantTimeEquals(receivedMAC, expectedMAC) else {
                throw SFTPError.protocolError("SSH EtM HMAC verification failed")
            }

            let cipherInner = buffer.subdata(in: (s + 4)..<(s + 4 + packetLen))
            let plainInner = try applyCTR(cipherInner)
            let padLen = Int(plainInner[plainInner.startIndex])
            let payloadLen = packetLen - 1 - padLen
            guard padLen >= 4, payloadLen >= 0 else {
                throw SFTPError.protocolError("Invalid EtM SSH padding length \(padLen)")
            }
            let payload = plainInner.subdata(in: (plainInner.startIndex + 1)..<(plainInner.startIndex + 1 + payloadLen))
            return (payload, total)
        } else {
            guard buffer.count >= Self.blockSize + macLen else { return nil }
            let firstPlain: Data
            if let cached = cachedFirstBlock {
                firstPlain = cached
            } else {
                let decrypted = try applyCTR(buffer.subdata(in: s..<(s + Self.blockSize)))
                cachedFirstBlock = decrypted
                firstPlain = decrypted
            }

            let f = firstPlain.startIndex
            let packetLen = Int(
                (UInt32(firstPlain[f]) << 24) |
                (UInt32(firstPlain[f + 1]) << 16) |
                (UInt32(firstPlain[f + 2]) << 8) |
                UInt32(firstPlain[f + 3])
            )
            let encryptedLen = 4 + packetLen
            guard packetLen >= 12,
                  packetLen <= Self.maxPacketLength,
                  encryptedLen % Self.blockSize == 0 else {
                throw SFTPError.protocolError("Invalid AES-CTR SSH packet length \(packetLen)")
            }
            let total = encryptedLen + macLen
            guard buffer.count >= total else { return nil }
            cachedFirstBlock = nil

            var fullPlain = Data(capacity: encryptedLen)
            fullPlain.append(firstPlain)
            if encryptedLen > Self.blockSize {
                let restCipher = buffer.subdata(in: (s + Self.blockSize)..<(s + encryptedLen))
                fullPlain.append(try applyCTR(restCipher))
            }

            let receivedMAC = buffer.subdata(in: (s + encryptedLen)..<(s + total))
            let expectedMAC = computeMAC(sequenceNumber: sequenceNumber, body: fullPlain)
            guard Self.constantTimeEquals(receivedMAC, expectedMAC) else {
                throw SFTPError.protocolError("SSH HMAC verification failed")
            }

            let padLen = Int(fullPlain[fullPlain.startIndex + 4])
            let payloadLen = packetLen - 1 - padLen
            guard padLen >= 4, payloadLen >= 0 else {
                throw SFTPError.protocolError("Invalid AES-CTR SSH padding length \(padLen)")
            }
            let payload = fullPlain.subdata(in: (fullPlain.startIndex + 5)..<(fullPlain.startIndex + 5 + payloadLen))
            return (payload, total)
        }
    }
}

/// Hardware-accelerated CommonCrypto AES block helper (ECB for batched CTR keystream + CBC/CTR for OpenSSH key decryption).
final class AESBlockContext {
    private var cryptor: CCCryptorRef?

    init(key: Data) throws {
        var ref: CCCryptorRef?
        let status = key.withUnsafeBytes { keyPtr -> CCCryptorStatus in
            CCCryptorCreate(
                CCOperation(kCCEncrypt),
                CCAlgorithm(kCCAlgorithmAES),
                CCOptions(kCCOptionECBMode),
                keyPtr.baseAddress,
                key.count,
                nil,
                &ref
            )
        }
        guard status == kCCSuccess, let ref else {
            throw SFTPError.keyExchangeFailed("CCCryptorCreate failed (\(status))")
        }
        self.cryptor = ref
    }

    deinit {
        if let cryptor {
            CCCryptorRelease(cryptor)
        }
    }

    func encryptBlocks(_ input: [UInt8]) throws -> [UInt8] {
        guard let cryptor else { throw SFTPError.channelClosed }
        var out = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        let status = CCCryptorUpdate(cryptor, input, input.count, &out, out.count, &moved)
        guard status == kCCSuccess, moved == input.count else {
            throw SFTPError.protocolError("CCCryptorUpdate failed (\(status))")
        }
        return out
    }

    static func decryptAESCTR(ciphertext: Data, key: Data, iv: Data) throws -> Data {
        guard (key.count == 16 || key.count == 24 || key.count == 32), iv.count == 16, ciphertext.count % 16 == 0 else {
            throw SFTPError.unsupportedKeyFormat("Invalid AES-CTR OpenSSH private key cipher block")
        }
        let ctx = try AESBlockContext(key: key)
        var r = SSHReader(data: iv)
        var hi = try r.readUInt64()
        var lo = try r.readUInt64()
        let blocks = ciphertext.count / 16
        var counters = [UInt8](repeating: 0, count: ciphertext.count)
        for b in 0..<blocks {
            let base = b * 16
            var hiBE = hi.bigEndian
            var loBE = lo.bigEndian
            withUnsafeBytes(of: &hiBE) { src in for k in 0..<8 { counters[base + k] = src[k] } }
            withUnsafeBytes(of: &loBE) { src in for k in 0..<8 { counters[base + 8 + k] = src[k] } }
            lo &+= 1
            if lo == 0 { hi &+= 1 }
        }
        var ks = try ctx.encryptBlocks(counters)
        let cBytes = Array(ciphertext)
        for i in 0..<ks.count { ks[i] ^= cBytes[i] }
        return Data(ks)
    }

    static func decryptAESCBC(ciphertext: Data, key: Data, iv: Data) throws -> Data {
        guard (key.count == 16 || key.count == 24 || key.count == 32), iv.count == 16, ciphertext.count % 16 == 0 else {
            throw SFTPError.unsupportedKeyFormat("Invalid AES-CBC OpenSSH private key cipher block")
        }
        var out = [UInt8](repeating: 0, count: ciphertext.count)
        var moved = 0
        let status = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                ciphertext.withUnsafeBytes { inPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        0, // raw CBC (OpenSSH handles deterministic padding inside private block)
                        keyPtr.baseAddress, key.count,
                        ivPtr.baseAddress,
                        inPtr.baseAddress, ciphertext.count,
                        &out, out.count,
                        &moved
                    )
                }
            }
        }
        guard status == kCCSuccess, moved == ciphertext.count else {
            throw SFTPError.invalidPassphrase
        }
        return Data(out)
    }
}

/// Stateful RFC 4253 §6.3 chained-IV CBC SSH packet cipher supporting `aes128-cbc`, `aes192-cbc`, `aes256-cbc`,
/// and `3des-cbc` across both EtM (`hmac-*-etm@openssh.com`) and standard Encrypt-and-MAC framing.
final class CBCSSHCipher: SSHPacketCipher {
    enum CipherKind: Sendable {
        case aes128
        case aes192
        case aes256
        case tripleDES

        var blockSize: Int {
            switch self {
            case .aes128, .aes192, .aes256: return 16
            case .tripleDES: return 8
            }
        }

        var keyLength: Int {
            switch self {
            case .aes128: return 16
            case .aes192, .tripleDES: return 24
            case .aes256: return 32
            }
        }

        var ccAlgorithm: CCAlgorithm {
            switch self {
            case .aes128, .aes192, .aes256: return CCAlgorithm(kCCAlgorithmAES)
            case .tripleDES: return CCAlgorithm(kCCAlgorithm3DES)
            }
        }
    }

    private static let maxPacketLength = 35_000_000

    private let kind: CipherKind
    private let macAlgorithm: AESCTRSSHCipher.MACAlgorithm
    private let macKey: SymmetricKey
    private var cryptor: CCCryptorRef?
    private var cachedFirstBlock: Data?

    init(
        operation: CCOperation,
        kind: CipherKind,
        keyData: Data,
        initialIV: Data,
        macKeyData: Data,
        macAlgorithm: AESCTRSSHCipher.MACAlgorithm
    ) throws {
        guard keyData.count >= kind.keyLength,
              initialIV.count >= kind.blockSize,
              macKeyData.count >= macAlgorithm.keyLength else {
            throw SFTPError.keyExchangeFailed("Invalid CBC cipher or HMAC key/IV lengths")
        }
        self.kind = kind
        self.macAlgorithm = macAlgorithm
        self.macKey = SymmetricKey(data: macKeyData.prefix(macAlgorithm.keyLength))

        var ref: CCCryptorRef?
        let status = keyData.prefix(kind.keyLength).withUnsafeBytes { keyPtr -> CCCryptorStatus in
            initialIV.prefix(kind.blockSize).withUnsafeBytes { ivPtr -> CCCryptorStatus in
                CCCryptorCreate(
                    operation,
                    kind.ccAlgorithm,
                    0, // Raw CBC without PKCS#7 padding; retains chained IV across CCCryptorUpdate calls
                    keyPtr.baseAddress,
                    kind.keyLength,
                    ivPtr.baseAddress,
                    &ref
                )
            }
        }
        guard status == kCCSuccess, let ref else {
            throw SFTPError.keyExchangeFailed("CCCryptorCreate CBC failed (\(status))")
        }
        self.cryptor = ref
    }

    deinit {
        if let cryptor {
            CCCryptorRelease(cryptor)
        }
    }

    private func updateBlocks(_ input: Data) throws -> Data {
        guard let cryptor else { throw SFTPError.channelClosed }
        guard !input.isEmpty, input.count % kind.blockSize == 0 else {
            throw SFTPError.protocolError("CBC input (\(input.count)) must align to block size \(kind.blockSize)")
        }
        var out = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        let status = input.withUnsafeBytes { ptr in
            CCCryptorUpdate(cryptor, ptr.baseAddress, input.count, &out, out.count, &moved)
        }
        guard status == kCCSuccess, moved == input.count else {
            throw SFTPError.protocolError("CCCryptorUpdate CBC failed (\(status))")
        }
        return Data(out)
    }

    private func computeMAC(sequenceNumber: UInt32, body: Data) -> Data {
        var msg = Data(capacity: 4 + body.count)
        var seqBE = sequenceNumber.bigEndian
        withUnsafeBytes(of: &seqBE) { msg.append(contentsOf: $0) }
        msg.append(body)

        switch macAlgorithm {
        case .hmacSHA256:
            return Data(HMAC<SHA256>.authenticationCode(for: msg, using: macKey))
        case .hmacSHA512:
            return Data(HMAC<SHA512>.authenticationCode(for: msg, using: macKey))
        case .hmacSHA1:
            return Data(HMAC<Insecure.SHA1>.authenticationCode(for: msg, using: macKey))
        }
    }

    private static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= (x ^ y) }
        return diff == 0
    }

    func encryptPacket(payload: Data, sequenceNumber: UInt32) throws -> Data {
        let blockSize = kind.blockSize
        if macAlgorithm.isEtM {
            let inner = 1 + payload.count
            var padLen = blockSize - (inner % blockSize)
            if padLen < 4 { padLen += blockSize }
            let packetLen = UInt32(inner + padLen)

            var plainInner = Data(capacity: Int(packetLen))
            plainInner.append(UInt8(padLen))
            plainInner.append(payload)
            plainInner.append(PlaintextSSHCipher.randomBytes(count: padLen))

            let cipherInner = try updateBlocks(plainInner)
            var lenAndCipher = Data(capacity: 4 + cipherInner.count)
            var lenBE = packetLen.bigEndian
            withUnsafeBytes(of: &lenBE) { lenAndCipher.append(contentsOf: $0) }
            lenAndCipher.append(cipherInner)

            let mac = computeMAC(sequenceNumber: sequenceNumber, body: lenAndCipher)
            lenAndCipher.append(mac)
            return lenAndCipher
        } else {
            let align = max(8, blockSize)
            let unpadded = 4 + 1 + payload.count
            var padLen = align - (unpadded % align)
            if padLen < 4 { padLen += align }
            if unpadded + padLen < 16 { padLen += align }
            let packetLen = UInt32(1 + payload.count + padLen)

            var plain = SSHWriter(capacity: 4 + Int(packetLen))
            plain.writeUInt32(packetLen)
            plain.writeByte(UInt8(padLen))
            plain.writeRawBytes(payload)
            plain.writeRawBytes(PlaintextSSHCipher.randomBytes(count: padLen))

            let mac = computeMAC(sequenceNumber: sequenceNumber, body: plain.data)
            var encrypted = try updateBlocks(plain.data)
            encrypted.append(mac)
            return encrypted
        }
    }

    func decryptPacket(from buffer: Data, sequenceNumber: UInt32) throws -> (payload: Data, consumed: Int)? {
        let blockSize = kind.blockSize
        let macLen = macAlgorithm.tagLength
        let s = buffer.startIndex

        if macAlgorithm.isEtM {
            guard buffer.count >= 4 + blockSize + macLen else { return nil }
            let packetLen = Int(
                (UInt32(buffer[s]) << 24) |
                (UInt32(buffer[s + 1]) << 16) |
                (UInt32(buffer[s + 2]) << 8) |
                UInt32(buffer[s + 3])
            )
            guard packetLen >= blockSize,
                  packetLen <= Self.maxPacketLength,
                  packetLen % blockSize == 0 else {
                throw SFTPError.protocolError("Invalid EtM CBC SSH packet length \(packetLen)")
            }
            let total = 4 + packetLen + macLen
            guard buffer.count >= total else { return nil }

            let lenAndCipher = buffer.subdata(in: s..<(s + 4 + packetLen))
            let receivedMAC = buffer.subdata(in: (s + 4 + packetLen)..<(s + total))
            let expectedMAC = computeMAC(sequenceNumber: sequenceNumber, body: lenAndCipher)
            guard Self.constantTimeEquals(receivedMAC, expectedMAC) else {
                throw SFTPError.protocolError("SSH EtM CBC HMAC verification failed")
            }

            let cipherInner = buffer.subdata(in: (s + 4)..<(s + 4 + packetLen))
            let plainInner = try updateBlocks(cipherInner)
            let padLen = Int(plainInner[plainInner.startIndex])
            let payloadLen = packetLen - 1 - padLen
            guard padLen >= 4, payloadLen >= 0 else {
                throw SFTPError.protocolError("Invalid EtM CBC SSH padding length \(padLen)")
            }
            let payload = plainInner.subdata(in: (plainInner.startIndex + 1)..<(plainInner.startIndex + 1 + payloadLen))
            return (payload, total)
        } else {
            guard buffer.count >= max(16, blockSize) + macLen else { return nil }
            let firstPlain: Data
            if let cached = cachedFirstBlock {
                firstPlain = cached
            } else {
                let decrypted = try updateBlocks(buffer.subdata(in: s..<(s + blockSize)))
                cachedFirstBlock = decrypted
                firstPlain = decrypted
            }

            let f = firstPlain.startIndex
            let packetLen = Int(
                (UInt32(firstPlain[f]) << 24) |
                (UInt32(firstPlain[f + 1]) << 16) |
                (UInt32(firstPlain[f + 2]) << 8) |
                UInt32(firstPlain[f + 3])
            )
            let encryptedLen = 4 + packetLen
            guard packetLen >= 12,
                  packetLen <= Self.maxPacketLength,
                  encryptedLen % max(8, blockSize) == 0 else {
                throw SFTPError.protocolError("Invalid CBC SSH packet length \(packetLen)")
            }
            let total = encryptedLen + macLen
            guard buffer.count >= total else { return nil }
            cachedFirstBlock = nil

            var fullPlain = Data(capacity: encryptedLen)
            fullPlain.append(firstPlain)
            if encryptedLen > blockSize {
                let restCipher = buffer.subdata(in: (s + blockSize)..<(s + encryptedLen))
                fullPlain.append(try updateBlocks(restCipher))
            }

            let receivedMAC = buffer.subdata(in: (s + encryptedLen)..<(s + total))
            let expectedMAC = computeMAC(sequenceNumber: sequenceNumber, body: fullPlain)
            guard Self.constantTimeEquals(receivedMAC, expectedMAC) else {
                throw SFTPError.protocolError("SSH CBC HMAC verification failed")
            }

            let padLen = Int(fullPlain[fullPlain.startIndex + 4])
            let payloadLen = packetLen - 1 - padLen
            guard padLen >= 4, payloadLen >= 0 else {
                throw SFTPError.protocolError("Invalid CBC SSH padding length \(padLen)")
            }
            let payload = fullPlain.subdata(in: (fullPlain.startIndex + 5)..<(fullPlain.startIndex + 5 + payloadLen))
            return (payload, total)
        }
    }
}
