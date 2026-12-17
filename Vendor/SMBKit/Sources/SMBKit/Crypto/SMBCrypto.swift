import CommonCrypto
import CryptoKit
import Foundation

/// Pure-Swift & CryptoKit/CommonCrypto cryptographic primitives for SMB 2.0.2–3.1.1:
/// - RFC 1320 MD4 & ARCFOUR (for NTLMv2 NTWFv2 & KEY_EXCH)
/// - NIST SP 800-108 Counter-Mode HMAC-SHA256 KDF
/// - Message Signing: HMAC-SHA256, AES-128-CMAC (RFC 4493), AES-128-GMAC
/// - AEAD Encryption: AES-128/256-GCM & AES-128/256-CCM (RFC 3610)
public enum SMBCrypto {

    // MARK: - Random Bytes

    public static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    // MARK: - RFC 1320 MD4 (Required for NTLMv2 Password Hash)

    public static func md4(_ input: Data) -> Data {
        var msg = Array(input)
        let bitLen = UInt64(msg.count) &* 8
        msg.append(0x80)
        while (msg.count % 64) != 56 {
            msg.append(0x00)
        }
        for shift in stride(from: 0, to: 64, by: 8) {
            msg.append(UInt8(truncatingIfNeeded: bitLen >> shift))
        }

        var a: UInt32 = 0x6745_2301
        var b: UInt32 = 0xEFCD_AB89
        var c: UInt32 = 0x98BA_DCFE
        var d: UInt32 = 0x1032_5476

        @inline(__always) func rotl(_ x: UInt32, _ s: UInt32) -> UInt32 {
            (x << s) | (x >> (32 - s))
        }

        for chunkStart in stride(from: 0, to: msg.count, by: 64) {
            var x = [UInt32](repeating: 0, count: 16)
            for i in 0..<16 {
                let p = chunkStart + i * 4
                x[i] = UInt32(msg[p])
                    | (UInt32(msg[p + 1]) << 8)
                    | (UInt32(msg[p + 2]) << 16)
                    | (UInt32(msg[p + 3]) << 24)
            }

            let aa = a, bb = b, cc = c, dd = d

            // Round 1
            let r1Idx = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]
            let r1Shift: [UInt32] = [3, 7, 11, 19]
            for step in 0..<16 {
                let f = (b & c) | ((~b) & d)
                let t = rotl(a &+ f &+ x[r1Idx[step]], r1Shift[step & 3])
                a = d; d = c; c = b; b = t
            }

            // Round 2
            let r2Idx = [0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15]
            let r2Shift: [UInt32] = [3, 5, 9, 13]
            for step in 0..<16 {
                let g = (b & c) | (b & d) | (c & d)
                let t = rotl(a &+ g &+ x[r2Idx[step]] &+ 0x5A82_7999, r2Shift[step & 3])
                a = d; d = c; c = b; b = t
            }

            // Round 3
            let r3Idx = [0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15]
            let r3Shift: [UInt32] = [3, 9, 11, 15]
            for step in 0..<16 {
                let h = b ^ c ^ d
                let t = rotl(a &+ h &+ x[r3Idx[step]] &+ 0x6ED9_EBA1, r3Shift[step & 3])
                a = d; d = c; c = b; b = t
            }

            a &+= aa; b &+= bb; c &+= cc; d &+= dd
        }

        var w = BinaryWriter(capacity: 16)
        w.writeUInt32LE(a)
        w.writeUInt32LE(b)
        w.writeUInt32LE(c)
        w.writeUInt32LE(d)
        return w.data
    }

    // MARK: - HMAC-MD5 & RC4 (NTLMv2)

    public static func hmacMD5(key: Data, message: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        let mac = HMAC<Insecure.MD5>.authenticationCode(for: message, using: symKey)
        return Data(mac)
    }

    public static func rc4(key: Data, data: Data) -> Data {
        let k = Array(key)
        guard !k.isEmpty else { return data }
        var s = Array(0..<256).map(UInt8.init)
        var j = 0
        for i in 0..<256 {
            j = (j + Int(s[i]) + Int(k[i % k.count])) & 0xFF
            s.swapAt(i, j)
        }
        var i = 0
        j = 0
        var out = [UInt8](repeating: 0, count: data.count)
        for (idx, byte) in data.enumerated() {
            i = (i + 1) & 0xFF
            j = (j + Int(s[i])) & 0xFF
            s.swapAt(i, j)
            let ks = s[(Int(s[i]) + Int(s[j])) & 0xFF]
            out[idx] = byte ^ ks
        }
        return Data(out)
    }

    // MARK: - NIST SP 800-108 Counter Mode HMAC-SHA256 KDF ([MS-SMB2] 3.1.4.2)

    public static func deriveKeySP800_108(
        ki: Data,
        labelASCIIWithNull: String,
        context: Data,
        bitLength: Int = 128
    ) -> Data {
        let byteLen = bitLength / 8
        let blocks = (byteLen + 31) / 32
        let symKey = SymmetricKey(data: ki)
        var labelBytes = Data(labelASCIIWithNull.utf8)
        if labelBytes.last != 0x00 {
            labelBytes.append(0x00) // [MS-SMB2] 3.1.4.2 labels include their C-string NUL terminator before SP800-108's 0x00 separator
        }
        var output = Data()
        output.reserveCapacity(blocks * 32)

        for counter in 1...blocks {
            var input = BinaryWriter(capacity: 4 + labelBytes.count + 1 + context.count + 4)
            input.writeUInt32BE(UInt32(counter))
            input.writeBytes(labelBytes)
            input.writeUInt8(0x00)
            input.writeBytes(context)
            input.writeUInt32BE(UInt32(bitLength))
            let mac = HMAC<SHA256>.authenticationCode(for: input.data, using: symKey)
            output.append(contentsOf: mac)
        }
        return Data(output.prefix(byteLen))
    }

    // MARK: - Single-Block Hardware AES-ECB Helper (for CMAC & CCM)

    private static func aesEncryptBlock(key: [UInt8], block16: [UInt8]) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let status = CCCrypt(
            CCOperation(kCCEncrypt),
            CCAlgorithm(kCCAlgorithmAES),
            CCOptions(kCCOptionECBMode),
            key, key.count,
            nil,
            block16, 16,
            &out, 16,
            &moved
        )
        guard status == kCCSuccess && moved == 16 else {
            throw SMBError.encryptionFailed("CCCrypt AES block failed (\(status))")
        }
        return out
    }

    // MARK: - RFC 4493 AES-128-CMAC

    public static func aes128CMAC(key: Data, message: Data) throws -> Data {
        let keyBytes = Array(key.prefix(16))
        guard keyBytes.count == 16 else {
            throw SMBError.encryptionFailed("AES-128-CMAC requires 16-byte key")
        }

        func leftShiftOneBit(_ block: [UInt8]) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: 16)
            var carry: UInt8 = 0
            for idx in stride(from: 15, through: 0, by: -1) {
                let nextCarry = (block[idx] & 0x80) != 0 ? UInt8(1) : UInt8(0)
                out[idx] = (block[idx] << 1) | carry
                carry = nextCarry
            }
            return out
        }

        let l = try aesEncryptBlock(key: keyBytes, block16: [UInt8](repeating: 0, count: 16))
        var k1 = leftShiftOneBit(l)
        if (l[0] & 0x80) != 0 { k1[15] ^= 0x87 }
        var k2 = leftShiftOneBit(k1)
        if (k1[0] & 0x80) != 0 { k2[15] ^= 0x87 }

        let msg = Array(message)
        let n = msg.isEmpty ? 1 : ((msg.count + 15) / 16)
        let complete = !msg.isEmpty && (msg.count % 16 == 0)

        var lastBlock = [UInt8](repeating: 0, count: 16)
        let lastStart = (n - 1) * 16
        let rem = msg.count - lastStart
        if complete {
            for i in 0..<16 {
                lastBlock[i] = msg[lastStart + i] ^ k1[i]
            }
        } else {
            for i in 0..<rem {
                lastBlock[i] = msg[lastStart + i]
            }
            lastBlock[rem] = 0x80
            for i in 0..<16 {
                lastBlock[i] ^= k2[i]
            }
        }

        var x = [UInt8](repeating: 0, count: 16)
        if n > 1 {
            for blk in 0..<(n - 1) {
                let base = blk * 16
                for i in 0..<16 { x[i] ^= msg[base + i] }
                x = try aesEncryptBlock(key: keyBytes, block16: x)
            }
        }
        for i in 0..<16 { x[i] ^= lastBlock[i] }
        let tag = try aesEncryptBlock(key: keyBytes, block16: x)
        return Data(tag)
    }

    // MARK: - SMB2/3 Message Signing ([MS-SMB2] 3.1.4.1)

    public static func signPDU(
        _ pdu: Data,
        algorithm: SMBSigningAlgorithm,
        signingKey: Data
    ) throws -> Data {
        guard pdu.count >= 64 else {
            throw SMBError.malformedPacket("Cannot sign PDU shorter than 64 bytes")
        }
        var copy = pdu
        // Zero signature bytes 48..<64 before computing MAC
        copy.replaceSubrange((copy.startIndex + 48)..<(copy.startIndex + 64), with: repeatElement(UInt8(0), count: 16))

        switch algorithm {
        case .hmacSHA256:
            let mac = HMAC<SHA256>.authenticationCode(for: copy, using: SymmetricKey(data: signingKey))
            return Data(Data(mac).prefix(16))

        case .aes128CMAC:
            return try aes128CMAC(key: signingKey, message: copy)

        case .aes128GMAC:
            let hdr = try SMB2Header.decode(from: copy)
            var nonce = BinaryWriter(capacity: 12)
            nonce.writeUInt64LE(hdr.messageID)
            var flagByte: UInt8 = 0
            if hdr.flags.contains(.serverToRedirector) { flagByte |= 0x01 }
            if hdr.command == .cancel { flagByte |= 0x02 }
            nonce.writeUInt8(flagByte)
            nonce.writeZeros(3)
            let gcmNonce = try AES.GCM.Nonce(data: nonce.data)
            let sealed = try AES.GCM.seal(Data(), using: SymmetricKey(data: signingKey.prefix(16)), nonce: gcmNonce, authenticating: copy)
            return Data(sealed.tag)
        }
    }

    public static func verifyPDUSignature(
        _ pdu: Data,
        algorithm: SMBSigningAlgorithm,
        signingKey: Data
    ) throws -> Bool {
        guard pdu.count >= 64 else { return false }
        let actual = Data(pdu[(pdu.startIndex + 48)..<(pdu.startIndex + 64)])
        let expected = try signPDU(pdu, algorithm: algorithm, signingKey: signingKey)
        // Constant-time comparison
        guard actual.count == expected.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(actual, expected) {
            diff |= (a ^ b)
        }
        return diff == 0
    }

    // MARK: - AES-128/256-GCM & AES-128/256-CCM AEAD ([MS-SMB2] 3.1.4.3, RFC 3610)

    public static func encryptTransform(
        plaintext: Data,
        sessionID: UInt64,
        cipher: SMBCipher,
        key: Data
    ) throws -> Data {
        let rawNonce = randomBytes(cipher.nonceByteCount)
        var transform = SMB2TransformHeader(
            nonce: rawNonce,
            originalMessageSize: UInt32(plaintext.count),
            flags: 0x0001,
            sessionID: sessionID
        )
        let aad = transform.aad

        let ciphertext: Data
        let tag: Data
        switch cipher {
        case .aes128GCM, .aes256GCM:
            let gcmNonce = try AES.GCM.Nonce(data: rawNonce)
            let sealed = try AES.GCM.seal(
                plaintext,
                using: SymmetricKey(data: key.prefix(cipher.keyByteCount)),
                nonce: gcmNonce,
                authenticating: aad
            )
            ciphertext = sealed.ciphertext
            tag = Data(sealed.tag)

        case .aes128CCM, .aes256CCM:
            (ciphertext, tag) = try ccmSeal(
                plaintext: plaintext,
                key: Data(key.prefix(cipher.keyByteCount)),
                nonce11: rawNonce,
                aad: aad
            )
        }

        transform.signature = tag
        var out = transform.encoded()
        out.append(ciphertext)
        return out
    }

    public static func decryptTransform(
        frame: Data,
        cipher: SMBCipher,
        key: Data
    ) throws -> (sessionID: UInt64, plaintext: Data) {
        let (header, ciphertext) = try SMB2TransformHeader.decode(from: frame)
        let aad = header.aad
        let rawNonce = Data(header.nonce.prefix(cipher.nonceByteCount))

        let plaintext: Data
        switch cipher {
        case .aes128GCM, .aes256GCM:
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: rawNonce),
                ciphertext: ciphertext,
                tag: header.signature
            )
            plaintext = try AES.GCM.open(
                box,
                using: SymmetricKey(data: key.prefix(cipher.keyByteCount)),
                authenticating: aad
            )

        case .aes128CCM, .aes256CCM:
            plaintext = try ccmOpen(
                ciphertext: ciphertext,
                tag16: header.signature,
                key: Data(key.prefix(cipher.keyByteCount)),
                nonce11: rawNonce,
                aad: aad
            )
        }

        guard plaintext.count == Int(header.originalMessageSize) else {
            throw SMBError.encryptionFailed("Decrypted length \(plaintext.count) != header \(header.originalMessageSize)")
        }
        return (header.sessionID, plaintext)
    }

    // MARK: - RFC 3610 AES-CCM (11-byte Nonce => L=4, M=16 tag)

    private static func ccmComputeCBCMAC(
        plaintext: [UInt8],
        keyBytes: [UInt8],
        nonce11: [UInt8],
        aad: [UInt8]
    ) throws -> [UInt8] {
        // L = 15 - 11 = 4, M = 16 => Flags = (hasAAD ? 0x40 : 0) | (((M-2)/2) << 3) | (L - 1)
        // ((16-2)/2) << 3 = 7 << 3 = 0x38; (4 - 1) = 3 => 0x40 | 0x38 | 0x03 = 0x7B (with AAD)
        var b0 = [UInt8](repeating: 0, count: 16)
        b0[0] = (aad.isEmpty ? 0x00 : 0x40) | 0x38 | 0x03
        for i in 0..<11 { b0[1 + i] = nonce11[i] }
        let len = UInt32(plaintext.count)
        b0[12] = UInt8((len >> 24) & 0xFF)
        b0[13] = UInt8((len >> 16) & 0xFF)
        b0[14] = UInt8((len >> 8) & 0xFF)
        b0[15] = UInt8(len & 0xFF)

        var x = try aesEncryptBlock(key: keyBytes, block16: b0)

        if !aad.isEmpty {
            var aadStream = [UInt8]()
            aadStream.reserveCapacity(((2 + aad.count + 15) / 16) * 16)
            aadStream.append(UInt8((aad.count >> 8) & 0xFF))
            aadStream.append(UInt8(aad.count & 0xFF))
            aadStream.append(contentsOf: aad)
            while (aadStream.count % 16) != 0 { aadStream.append(0) }
            for offset in stride(from: 0, to: aadStream.count, by: 16) {
                for i in 0..<16 { x[i] ^= aadStream[offset + i] }
                x = try aesEncryptBlock(key: keyBytes, block16: x)
            }
        }

        var offset = 0
        while offset < plaintext.count {
            let chunk = min(16, plaintext.count - offset)
            for i in 0..<chunk { x[i] ^= plaintext[offset + i] }
            x = try aesEncryptBlock(key: keyBytes, block16: x)
            offset += chunk
        }
        return x
    }

    private static func ccmCounterBlock(nonce11: [UInt8], counter: UInt32) -> [UInt8] {
        var a = [UInt8](repeating: 0, count: 16)
        a[0] = 0x03 // L - 1 = 4 - 1 = 3
        for i in 0..<11 { a[1 + i] = nonce11[i] }
        a[12] = UInt8((counter >> 24) & 0xFF)
        a[13] = UInt8((counter >> 16) & 0xFF)
        a[14] = UInt8((counter >> 8) & 0xFF)
        a[15] = UInt8(counter & 0xFF)
        return a
    }

    private static func ccmSeal(plaintext: Data, key: Data, nonce11: Data, aad: Data) throws -> (Data, Data) {
        let keyBytes = Array(key)
        let nonceBytes = Array(nonce11)
        guard nonceBytes.count == 11 else {
            throw SMBError.encryptionFailed("AES-CCM requires 11-byte nonce")
        }
        let pt = Array(plaintext)
        let mac = try ccmComputeCBCMAC(plaintext: pt, keyBytes: keyBytes, nonce11: nonceBytes, aad: Array(aad))
        let s0 = try aesEncryptBlock(key: keyBytes, block16: ccmCounterBlock(nonce11: nonceBytes, counter: 0))
        var tag = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { tag[i] = mac[i] ^ s0[i] }

        var ct = [UInt8](repeating: 0, count: pt.count)
        var blkCounter: UInt32 = 1
        var offset = 0
        while offset < pt.count {
            let s = try aesEncryptBlock(key: keyBytes, block16: ccmCounterBlock(nonce11: nonceBytes, counter: blkCounter))
            let chunk = min(16, pt.count - offset)
            for i in 0..<chunk { ct[offset + i] = pt[offset + i] ^ s[i] }
            offset += chunk
            blkCounter &+= 1
        }
        return (Data(ct), Data(tag))
    }

    private static func ccmOpen(ciphertext: Data, tag16: Data, key: Data, nonce11: Data, aad: Data) throws -> Data {
        let keyBytes = Array(key)
        let nonceBytes = Array(nonce11)
        guard nonceBytes.count == 11, tag16.count == 16 else {
            throw SMBError.encryptionFailed("Invalid AES-CCM nonce/tag length")
        }
        let ct = Array(ciphertext)
        var pt = [UInt8](repeating: 0, count: ct.count)
        var blkCounter: UInt32 = 1
        var offset = 0
        while offset < ct.count {
            let s = try aesEncryptBlock(key: keyBytes, block16: ccmCounterBlock(nonce11: nonceBytes, counter: blkCounter))
            let chunk = min(16, ct.count - offset)
            for i in 0..<chunk { pt[offset + i] = ct[offset + i] ^ s[i] }
            offset += chunk
            blkCounter &+= 1
        }

        let mac = try ccmComputeCBCMAC(plaintext: pt, keyBytes: keyBytes, nonce11: nonceBytes, aad: Array(aad))
        let s0 = try aesEncryptBlock(key: keyBytes, block16: ccmCounterBlock(nonce11: nonceBytes, counter: 0))
        var diff: UInt8 = 0
        let tagBytes = Array(tag16)
        for i in 0..<16 {
            diff |= (mac[i] ^ s0[i]) ^ tagBytes[i]
        }
        guard diff == 0 else {
            throw SMBError.encryptionFailed("AES-CCM tag authentication failed")
        }
        return Data(pt)
    }
}
