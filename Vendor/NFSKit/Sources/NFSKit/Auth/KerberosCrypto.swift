import CommonCrypto
import CryptoKit
import Foundation

/// RFC 3961 / RFC 3962 AES-128/256-CTS-HMAC-SHA1-96 key derivation, encryption, checksums,
/// and RFC 4121 GSS-API v2 (`GetMIC`, `VerifyMIC`, `Wrap`, `Unwrap`) token cryptography.
enum KerberosCrypto {
    enum EncryptionType: Int32, Sendable, Equatable {
        case aes128CTS = 17 // aes128-cts-hmac-sha1-96
        case aes256CTS = 18 // aes256-cts-hmac-sha1-96

        var keyBytes: Int {
            switch self {
            case .aes128CTS: return 16
            case .aes256CTS: return 32
            }
        }

        var checksumType: Int32 {
            switch self {
            case .aes128CTS: return 15 // hmac-sha1-96-aes128
            case .aes256CTS: return 16 // hmac-sha1-96-aes256
            }
        }
    }

    struct SessionKey: Sendable, Equatable {
        let etype: EncryptionType
        let keyData: Data
    }

    static let blockSize = 16
    static let macLength = 12

    // MARK: - RFC 3961 §5.1 128-bit n-fold & Key Derivation (`DK`)

    static func nfold128(_ input: Data) -> Data {
        precondition(!input.isEmpty, "n-fold input must be non-empty")
        let inBytes = Array(input)
        let inLen = inBytes.count
        let outLen = 16
        let lcm = (inLen * outLen) / gcd(inLen, outLen)

        var out = [UInt8](repeating: 0, count: outLen)
        var carry = 0

        for i in stride(from: lcm - 1, through: 0, by: -1) {
            let msbit = (
                ((inLen << 3) - 1)
                + (((inLen << 3) + 13) * (i / inLen))
                + ((inLen - (i % inLen)) << 3)
            ) % (inLen << 3)
            let idx1 = ((inLen - 1) - (msbit >> 3)) % inLen
            let idx2 = (inLen - (msbit >> 3)) % inLen
            let b1 = Int(inBytes[idx1]) & 0xFF
            let b2 = Int(inBytes[idx2]) & 0xFF
            let rotated = (((b1 << 8) | b2) >> ((msbit & 7) + 1)) & 0xFF

            carry += rotated + Int(out[i % outLen])
            out[i % outLen] = UInt8(carry & 0xFF)
            carry >>= 8
        }

        while carry != 0 {
            for i in stride(from: outLen - 1, through: 0, by: -1) {
                carry += Int(out[i])
                out[i] = UInt8(carry & 0xFF)
                carry >>= 8
            }
        }
        return Data(out)
    }

    static func deriveKey(baseKey: Data, constant: Data) throws -> Data {
        guard baseKey.count == 16 || baseKey.count == 32 else {
            throw NFSError.rpcFailure("Unsupported Kerberos AES key length \(baseKey.count)")
        }
        let folded = nfold128(constant)
        let k1 = try aesECBBlock(operation: CCOperation(kCCEncrypt), key: baseKey, block: folded)
        if baseKey.count == 16 {
            return k1
        }
        let k2 = try aesECBBlock(operation: CCOperation(kCCEncrypt), key: baseKey, block: k1)
        var combined = Data(capacity: 32)
        combined.append(k1)
        combined.append(k2)
        return combined
    }

    static func stringToKey(
        password: String,
        salt: Data,
        iterations: UInt32 = 4096,
        etype: EncryptionType
    ) throws -> SessionKey {
        let pwBytes = Array(password.utf8)
        let saltBytes = Array(salt)
        let keyLen = etype.keyBytes
        var tkey = [UInt8](repeating: 0, count: keyLen)

        let status: Int32 = pwBytes.withUnsafeBufferPointer { pwBuf in
            saltBytes.withUnsafeBufferPointer { saltBuf in
                let pwPtr = pwBuf.baseAddress?.withMemoryRebound(to: Int8.self, capacity: pwBytes.count) { $0 }
                return CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pwPtr,
                    pwBytes.count,
                    saltBuf.baseAddress,
                    saltBytes.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                    max(1, iterations),
                    &tkey,
                    keyLen
                )
            }
        }
        guard status == kCCSuccess else {
            throw NFSError.rpcFailure("Kerberos PBKDF2-HMAC-SHA1 failed (\(status))")
        }
        let dk = try deriveKey(baseKey: Data(tkey), constant: Data("kerberos".utf8))
        return SessionKey(etype: etype, keyData: dk)
    }

    // MARK: - RFC 3961 Usage Keys (`Ke`, `Ki`, `Kc`) & Checksum

    private static func usageConstant(usage: UInt32, suffix: UInt8) -> Data {
        var d = Data(capacity: 5)
        var be = usage.bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
        d.append(suffix)
        return d
    }

    static func checksum(key: SessionKey, usage: UInt32, message: Data) throws -> Data {
        let kc = try deriveKey(baseKey: key.keyData, constant: usageConstant(usage: usage, suffix: 0x99))
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: kc))
        return Data(mac.prefix(macLength))
    }

    // MARK: - RFC 3962 AES-CTS-HMAC-SHA1-96 (`CBC-CS3`) Encrypt & Decrypt

    static func encrypt(key: SessionKey, usage: UInt32, plaintext: Data, confounder: Data? = nil) throws -> Data {
        let ke = try deriveKey(baseKey: key.keyData, constant: usageConstant(usage: usage, suffix: 0xAA))
        let ki = try deriveKey(baseKey: key.keyData, constant: usageConstant(usage: usage, suffix: 0x55))

        let conf = confounder ?? randomBytes(count: blockSize)
        precondition(conf.count == blockSize)
        var fullPlain = Data(capacity: blockSize + plaintext.count)
        fullPlain.append(conf)
        fullPlain.append(plaintext)

        let cipherBody = try aesCTSEncrypt(key: ke, input: fullPlain)
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: fullPlain, using: SymmetricKey(data: ki))

        var out = Data(capacity: cipherBody.count + macLength)
        out.append(cipherBody)
        out.append(contentsOf: mac.prefix(macLength))
        return out
    }

    static func decrypt(key: SessionKey, usage: UInt32, ciphertext: Data) throws -> Data {
        guard ciphertext.count >= blockSize + macLength else {
            throw NFSError.rpcFailure("Truncated Kerberos AES-CTS ciphertext (\(ciphertext.count) bytes)")
        }
        let ke = try deriveKey(baseKey: key.keyData, constant: usageConstant(usage: usage, suffix: 0xAA))
        let ki = try deriveKey(baseKey: key.keyData, constant: usageConstant(usage: usage, suffix: 0x55))

        let bodyLen = ciphertext.count - macLength
        let cipherBody = ciphertext.prefix(bodyLen)
        let receivedMAC = ciphertext.suffix(macLength)

        let fullPlain = try aesCTSDecrypt(key: ke, input: cipherBody)
        let expectedMAC = Data(HMAC<Insecure.SHA1>.authenticationCode(for: fullPlain, using: SymmetricKey(data: ki)).prefix(macLength))
        guard constantTimeEquals(receivedMAC, expectedMAC) else {
            throw NFSError.transportError("Kerberos decryption integrity check failed (wrong password or key)", posixCode: EACCES)
        }
        return Data(fullPlain.dropFirst(blockSize))
    }

    // MARK: - RFC 4121 GSS-API v2 Per-Message Tokens (`GetMIC`, `VerifyMIC`, `Wrap`, `Unwrap`)

    static func makeMICToken(
        key: SessionKey,
        sentByAcceptor: Bool = false,
        acceptorSubkey: Bool,
        sequenceNumber: UInt64,
        message: Data
    ) throws -> Data {
        var header = Data(capacity: 16)
        header.append(contentsOf: [0x04, 0x04]) // TOK_ID for MIC
        var flags: UInt8 = 0
        if sentByAcceptor { flags |= 0x01 }
        if acceptorSubkey { flags |= 0x04 }
        header.append(flags)
        header.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        var seqBE = sequenceNumber.bigEndian
        withUnsafeBytes(of: &seqBE) { header.append(contentsOf: $0) }

        let usage: UInt32 = sentByAcceptor ? 23 : 25
        var toSign = Data(capacity: message.count + 16)
        toSign.append(message)
        toSign.append(header)
        let sgn = try checksum(key: key, usage: usage, message: toSign)

        var token = Data(capacity: 28)
        token.append(header)
        token.append(sgn)
        return token
    }

    static func verifyMICToken(
        key: SessionKey,
        expectFromAcceptor: Bool,
        acceptorSubkey: Bool,
        message: Data,
        micToken: Data
    ) throws {
        guard micToken.count == 16 + macLength else {
            throw NFSError.rpcFailure("Invalid RFC 4121 GSS MIC token length (\(micToken.count))")
        }
        let s = micToken.startIndex
        guard micToken[s] == 0x04, micToken[s + 1] == 0x04 else {
            throw NFSError.rpcFailure("Unsupported GSS MIC token ID")
        }
        let flags = micToken[s + 2]
        let isFromAcceptor = (flags & 0x01) != 0
        guard isFromAcceptor == expectFromAcceptor else {
            throw NFSError.rpcFailure("GSS MIC direction flag mismatch")
        }
        _ = acceptorSubkey // Allow server flexibility on flag bit 0x04 if single key matches

        let header = micToken.subdata(in: s..<(s + 16))
        let receivedSgn = micToken.subdata(in: (s + 16)..<(s + 28))
        let usage: UInt32 = expectFromAcceptor ? 23 : 25

        var toSign = Data(capacity: message.count + 16)
        toSign.append(message)
        toSign.append(header)
        let expectedSgn = try checksum(key: key, usage: usage, message: toSign)
        guard constantTimeEquals(receivedSgn, expectedSgn) else {
            throw NFSError.rpcFailure("RPCSEC_GSS MIC signature verification failed")
        }
    }

    static func wrapConfidential(
        key: SessionKey,
        sentByAcceptor: Bool = false,
        acceptorSubkey: Bool,
        sequenceNumber: UInt64,
        plaintext: Data
    ) throws -> Data {
        var flags: UInt8 = 0x02 // Sealed
        if sentByAcceptor { flags |= 0x01 }
        if acceptorSubkey { flags |= 0x04 }

        var header = Data(capacity: 16)
        header.append(contentsOf: [0x05, 0x04]) // TOK_ID for Wrap
        header.append(flags)
        header.append(0xFF)
        header.append(contentsOf: [0x00, 0x00]) // EC = 0
        header.append(contentsOf: [0x00, 0x00]) // RRC = 0
        var seqBE = sequenceNumber.bigEndian
        withUnsafeBytes(of: &seqBE) { header.append(contentsOf: $0) }

        var toEncrypt = Data(capacity: plaintext.count + 16)
        toEncrypt.append(plaintext)
        toEncrypt.append(header)

        let usage: UInt32 = sentByAcceptor ? 22 : 24
        let encrypted = try encrypt(key: key, usage: usage, plaintext: toEncrypt)

        var token = Data(capacity: 16 + encrypted.count)
        token.append(header)
        token.append(encrypted)
        return token
    }

    static func unwrapConfidential(
        key: SessionKey,
        expectFromAcceptor: Bool,
        acceptorSubkey: Bool,
        wrapToken: Data
    ) throws -> Data {
        guard wrapToken.count >= 16 + blockSize + 16 + macLength else {
            throw NFSError.rpcFailure("Truncated RFC 4121 GSS Wrap token (\(wrapToken.count) bytes)")
        }
        let s = wrapToken.startIndex
        guard wrapToken[s] == 0x05, wrapToken[s + 1] == 0x04 else {
            throw NFSError.rpcFailure("Unsupported GSS Wrap token ID")
        }
        let flags = wrapToken[s + 2]
        guard (flags & 0x02) != 0 else {
            throw NFSError.rpcFailure("Expected sealed (confidential) GSS Wrap token for krb5p")
        }
        let isFromAcceptor = (flags & 0x01) != 0
        guard isFromAcceptor == expectFromAcceptor else {
            throw NFSError.rpcFailure("GSS Wrap direction flag mismatch")
        }
        _ = acceptorSubkey

        let ec = Int((UInt16(wrapToken[s + 4]) << 8) | UInt16(wrapToken[s + 5]))
        let rrc = Int((UInt16(wrapToken[s + 6]) << 8) | UInt16(wrapToken[s + 7]))

        let outerHeader = wrapToken.subdata(in: s..<(s + 16))
        let rawBody = wrapToken.subdata(in: (s + 16)..<wrapToken.endIndex)
        let cipherBody: Data
        if rrc > 0, !rawBody.isEmpty {
            // Undo RFC 4121 §4.2.5 Right Rotation Count (used by MIT krb5 / libntirpc gss_wrap_iov)
            let shift = rrc % rawBody.count
            if shift == 0 {
                cipherBody = rawBody
            } else {
                var unrotated = Data(capacity: rawBody.count)
                let split = rawBody.startIndex + shift
                unrotated.append(rawBody[split..<rawBody.endIndex])
                unrotated.append(rawBody[rawBody.startIndex..<split])
                cipherBody = unrotated
            }
        } else {
            cipherBody = rawBody
        }

        let usage: UInt32 = expectFromAcceptor ? 22 : 24
        let decrypted = try decrypt(key: key, usage: usage, ciphertext: cipherBody)
        guard decrypted.count >= ec + 16 else {
            throw NFSError.rpcFailure("Decrypted GSS Wrap payload shorter than EC + inner header")
        }

        var expectedInnerHeader = outerHeader
        expectedInnerHeader[expectedInnerHeader.startIndex + 6] = 0
        expectedInnerHeader[expectedInnerHeader.startIndex + 7] = 0
        let actualInnerHeader = decrypted.suffix(16)
        guard constantTimeEquals(actualInnerHeader, expectedInnerHeader) else {
            throw NFSError.rpcFailure("GSS Wrap inner header integrity mismatch")
        }

        return Data(decrypted.prefix(decrypted.count - ec - 16))
    }

    // MARK: - Low-Level AES-ECB & CBC-CS3 Primitives

    private static func aesCTSEncrypt(key: Data, input: Data) throws -> Data {
        precondition(input.count >= blockSize)
        if input.count == blockSize {
            return try aesECBBlock(operation: CCOperation(kCCEncrypt), key: key, block: input)
        }
        let bytes = Array(input)
        let fullBlocks = (bytes.count - 1) / blockSize // number of blocks before final (1..16 byte) block
        let lastLen = bytes.count - fullBlocks * blockSize // 1...16

        var prev = [UInt8](repeating: 0, count: blockSize)
        var blocksOut: [[UInt8]] = []
        blocksOut.reserveCapacity(fullBlocks + 1)

        for b in 0..<fullBlocks {
            let off = b * blockSize
            var xored = [UInt8](repeating: 0, count: blockSize)
            for k in 0..<blockSize {
                xored[k] = bytes[off + k] ^ prev[k]
            }
            let enc = Array(try aesECBBlock(operation: CCOperation(kCCEncrypt), key: key, block: Data(xored)))
            blocksOut.append(enc)
            prev = enc
        }

        // Final block (1...16 bytes) zero-padded to 16 bytes, XORed with prev (`E_{n-2}`)
        let lastOff = fullBlocks * blockSize
        var lastXored = prev
        for k in 0..<lastLen {
            lastXored[k] ^= bytes[lastOff + k]
        }
        let eLast = Array(try aesECBBlock(operation: CCOperation(kCCEncrypt), key: key, block: Data(lastXored)))

        // CBC-CS3 unconditionally swaps last two ciphertext blocks (`eLast` followed by `prev[0..<lastLen]`)
        var out = Data(capacity: bytes.count)
        if fullBlocks >= 2 {
            for b in 0..<(fullBlocks - 1) {
                out.append(contentsOf: blocksOut[b])
            }
        }
        out.append(contentsOf: eLast)
        out.append(contentsOf: prev.prefix(lastLen))
        return out
    }

    private static func aesCTSDecrypt(key: Data, input: Data) throws -> Data {
        precondition(input.count >= blockSize)
        if input.count == blockSize {
            return try aesECBBlock(operation: CCOperation(kCCDecrypt), key: key, block: input)
        }
        let bytes = Array(input)
        let fullBlocks = (bytes.count - 1) / blockSize
        let lastLen = bytes.count - fullBlocks * blockSize // 1...16

        var out = Data(capacity: bytes.count)
        var prev = [UInt8](repeating: 0, count: blockSize)

        if fullBlocks >= 2 {
            for b in 0..<(fullBlocks - 1) {
                let off = b * blockSize
                let cBlock = Data(bytes[off..<(off + blockSize)])
                let dec = Array(try aesECBBlock(operation: CCOperation(kCCDecrypt), key: key, block: cBlock))
                for k in 0..<blockSize {
                    out.append(dec[k] ^ prev[k])
                }
                prev = Array(cBlock)
            }
        }

        let penultOff = (fullBlocks - 1) * blockSize
        let xBlock = Data(bytes[penultOff..<(penultOff + blockSize)])
        let ySlice = Array(bytes[(penultOff + blockSize)..<bytes.count]) // length = lastLen

        let d = Array(try aesECBBlock(operation: CCOperation(kCCDecrypt), key: key, block: xBlock))
        // Reconstruct E_{n-2} = ySlice (lastLen bytes) || d[lastLen..<16]
        var ePenult = [UInt8](repeating: 0, count: blockSize)
        for k in 0..<lastLen { ePenult[k] = ySlice[k] }
        for k in lastLen..<blockSize { ePenult[k] = d[k] }

        let pPenultRaw = Array(try aesECBBlock(operation: CCOperation(kCCDecrypt), key: key, block: Data(ePenult)))
        for k in 0..<blockSize {
            out.append(pPenultRaw[k] ^ prev[k])
        }
        for k in 0..<lastLen {
            out.append(d[k] ^ ySlice[k])
        }
        return out
    }

    private static func aesECBBlock(operation: CCOperation, key: Data, block: Data) throws -> Data {
        var out = [UInt8](repeating: 0, count: block.count)
        var moved = 0
        let status = key.withUnsafeBytes { keyPtr in
            block.withUnsafeBytes { inPtr in
                CCCrypt(
                    operation,
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode),
                    keyPtr.baseAddress, key.count,
                    nil,
                    inPtr.baseAddress, block.count,
                    &out, out.count,
                    &moved
                )
            }
        }
        guard status == kCCSuccess, moved == block.count else {
            throw NFSError.rpcFailure("Kerberos AES block operation failed (\(status))")
        }
        return Data(out)
    }

    static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        var rng = SystemRandomNumberGenerator()
        for i in 0..<count {
            bytes[i] = UInt8.random(in: 0...255, using: &rng)
        }
        return Data(bytes)
    }

    static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= (x ^ y) }
        return diff == 0
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        var x = a, y = b
        while y != 0 {
            let t = x % y
            x = y
            y = t
        }
        return x
    }
}
