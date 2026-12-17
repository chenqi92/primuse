import CryptoKit
import Foundation

/// Pure-Swift 6 constant-structure Montgomery modular arithmetic, RFC 2409 / 3526 / 4419 Diffie-Hellman,
/// and RFC 4253 §6.6 `ssh-dss` (DSA) signing & verification with zero external dependencies.
enum SSHModMath {
    /// Unsigned arbitrary-precision integer represented as normalized little-endian 64-bit limbs.
    struct BigUInt: Sendable, Equatable {
        var limbs: [UInt64]

        static let zero = BigUInt(limbs: [])
        static let one = BigUInt(limbs: [1])
        static let two = BigUInt(limbs: [2])

        init(limbs: [UInt64]) {
            var copy = limbs
            while copy.last == 0 {
                copy.removeLast()
            }
            self.limbs = copy
        }

        init(word: UInt64) {
            self.limbs = word == 0 ? [] : [word]
        }

        init(bigEndianBytes data: Data) {
            let bytes = Array(data.drop(while: { $0 == 0 }))
            if bytes.isEmpty {
                self.limbs = []
                return
            }
            let limbCount = (bytes.count + 7) / 8
            var out = [UInt64](repeating: 0, count: limbCount)
            var byteIndex = bytes.count - 1
            var limbIndex = 0
            while byteIndex >= 0 {
                var word: UInt64 = 0
                var shift: UInt64 = 0
                let stop = max(0, byteIndex - 7)
                var cur = byteIndex
                while cur >= stop {
                    word |= UInt64(bytes[cur]) << shift
                    shift += 8
                    if cur == 0 { break }
                    cur -= 1
                }
                out[limbIndex] = word
                limbIndex += 1
                byteIndex -= 8
            }
            while out.last == 0 {
                out.removeLast()
            }
            self.limbs = out
        }

        init(hex: String) {
            let clean = hex.filter { !$0.isWhitespace }
            var bytes = [UInt8]()
            bytes.reserveCapacity((clean.count + 1) / 2)
            var idx = clean.startIndex
            if clean.count % 2 != 0 {
                let next = clean.index(after: idx)
                bytes.append(UInt8(clean[idx..<next], radix: 16) ?? 0)
                idx = next
            }
            while idx < clean.endIndex {
                let next = clean.index(idx, offsetBy: 2)
                bytes.append(UInt8(clean[idx..<next], radix: 16) ?? 0)
                idx = next
            }
            self.init(bigEndianBytes: Data(bytes))
        }

        var isZero: Bool { limbs.isEmpty }
        var isOne: Bool { limbs.count == 1 && limbs[0] == 1 }
        var isOdd: Bool { !limbs.isEmpty && (limbs[0] & 1) == 1 }

        var bitLength: Int {
            guard let top = limbs.last else { return 0 }
            return (limbs.count - 1) * 64 + (64 - top.leadingZeroBitCount)
        }

        var bigEndianBytes: Data {
            guard !limbs.isEmpty else { return Data([0]) }
            var raw = [UInt8]()
            raw.reserveCapacity(limbs.count * 8)
            for i in stride(from: limbs.count - 1, through: 0, by: -1) {
                var be = limbs[i].bigEndian
                withUnsafeBytes(of: &be) { raw.append(contentsOf: $0) }
            }
            let trimmed = raw.drop(while: { $0 == 0 })
            return trimmed.isEmpty ? Data([0]) : Data(trimmed)
        }

        func bigEndianBytes(paddedTo length: Int) -> Data {
            let minimal = isZero ? Data() : bigEndianBytes
            if minimal.count >= length {
                return minimal.suffix(length)
            }
            var out = Data(repeating: 0, count: length - minimal.count)
            out.append(minimal)
            return out
        }

        func testBit(_ bit: Int) -> Bool {
            let limbIdx = bit >> 6
            guard limbIdx < limbs.count else { return false }
            let bitIdx = bit & 63
            return ((limbs[limbIdx] >> bitIdx) & 1) == 1
        }

        static func compare(_ a: BigUInt, _ b: BigUInt) -> Int {
            if a.limbs.count != b.limbs.count {
                return a.limbs.count < b.limbs.count ? -1 : 1
            }
            for i in stride(from: a.limbs.count - 1, through: 0, by: -1) {
                if a.limbs[i] != b.limbs[i] {
                    return a.limbs[i] < b.limbs[i] ? -1 : 1
                }
            }
            return 0
        }

        /// Computes `a - b` assuming `a >= b`.
        static func subtract(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
            var out = a.limbs
            var borrow: UInt64 = 0
            for i in 0..<out.count {
                let bi = i < b.limbs.count ? b.limbs[i] : 0
                let (d1, c1) = out[i].subtractingReportingOverflow(bi)
                let (d2, c2) = d1.subtractingReportingOverflow(borrow)
                out[i] = d2
                borrow = (c1 ? 1 : 0) + (c2 ? 1 : 0)
            }
            return BigUInt(limbs: out)
        }

        /// Bitwise shift-and-subtract remainder `a mod m` (`m > 0`).
        static func modulo(_ a: BigUInt, by m: BigUInt) -> BigUInt {
            precondition(!m.isZero, "Division by zero")
            if compare(a, m) < 0 { return a }
            var rem = BigUInt.zero
            for bit in stride(from: a.bitLength - 1, through: 0, by: -1) {
                rem = rem.shiftedLeftOneBit(orLowBit: a.testBit(bit) ? 1 : 0)
                if compare(rem, m) >= 0 {
                    rem = subtract(rem, m)
                }
            }
            return rem
        }

        /// Modular addition `(a + b) mod m` assuming `0 <= a, b < m`.
        static func addMod(_ a: BigUInt, _ b: BigUInt, modulus m: BigUInt) -> BigUInt {
            let diff = subtract(m, b)
            if compare(a, diff) >= 0 {
                return subtract(a, diff)
            }
            let n = max(a.limbs.count, b.limbs.count)
            var out = [UInt64](repeating: 0, count: n + 1)
            var carry: UInt64 = 0
            for i in 0..<n {
                let ai = i < a.limbs.count ? a.limbs[i] : 0
                let bi = i < b.limbs.count ? b.limbs[i] : 0
                let (s1, c1) = ai.addingReportingOverflow(bi)
                let (s2, c2) = s1.addingReportingOverflow(carry)
                out[i] = s2
                carry = (c1 ? 1 : 0) + (c2 ? 1 : 0)
            }
            out[n] = carry
            let sum = BigUInt(limbs: out)
            return compare(sum, m) >= 0 ? subtract(sum, m) : sum
        }

        private func shiftedLeftOneBit(orLowBit low: UInt64) -> BigUInt {
            if limbs.isEmpty {
                return low == 0 ? .zero : .one
            }
            var out = [UInt64](repeating: 0, count: limbs.count + 1)
            var carry = low & 1
            for i in 0..<limbs.count {
                let nextCarry = limbs[i] >> 63
                out[i] = (limbs[i] << 1) | carry
                carry = nextCarry
            }
            out[limbs.count] = carry
            return BigUInt(limbs: out)
        }
    }

    /// Montgomery modular arithmetic context for any odd modulus `m > 1`.
    struct MontgomeryModulus: Sendable {
        let modulus: BigUInt
        private let k: Int
        private let mLimbs: [UInt64]
        private let mPrime: UInt64
        private let r2Limbs: [UInt64]

        init(_ m: BigUInt) throws {
            guard m.isOdd, BigUInt.compare(m, .one) > 0 else {
                throw SFTPError.keyExchangeFailed("Modulus must be an odd integer > 1")
            }
            self.modulus = m
            let k = m.limbs.count
            self.k = k
            self.mLimbs = m.limbs

            // Newton-Raphson inverse mod 2^64: m0 * inv == 1 (mod 2^64), mPrime = -inv (mod 2^64)
            let m0 = m.limbs[0]
            var inv: UInt64 = 1
            for _ in 0..<6 {
                inv = inv &* (2 &- (m0 &* inv))
            }
            self.mPrime = 0 &- inv

            // Compute R^2 = 2^(128 * k) mod m via 128 * k modular doublings of 1.
            var r = BigUInt.one
            let totalBits = 128 * k
            for _ in 0..<totalBits {
                r = BigUInt.addMod(r, r, modulus: m)
            }
            var padded = r.limbs
            if padded.count < k {
                padded.append(contentsOf: repeatElement(0, count: k - padded.count))
            }
            self.r2Limbs = padded
        }

        func modMul(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
            let aRed = BigUInt.compare(a, modulus) >= 0 ? BigUInt.modulo(a, by: modulus) : a
            let bRed = BigUInt.compare(b, modulus) >= 0 ? BigUInt.modulo(b, by: modulus) : b
            let aBar = montMul(pad(aRed), r2Limbs)
            let bBar = montMul(pad(bRed), r2Limbs)
            let prodBar = montMul(aBar, bBar)
            var onePadded = [UInt64](repeating: 0, count: k)
            onePadded[0] = 1
            return BigUInt(limbs: montMul(prodBar, onePadded))
        }

        func modPow(base: BigUInt, exponent: BigUInt) -> BigUInt {
            if exponent.isZero {
                return .one
            }
            let baseRed = BigUInt.compare(base, modulus) >= 0 ? BigUInt.modulo(base, by: modulus) : base
            if baseRed.isZero {
                return .zero
            }
            var onePadded = [UInt64](repeating: 0, count: k)
            onePadded[0] = 1
            var acc = montMul(onePadded, r2Limbs) // 1 * R mod m
            let baseBar = montMul(pad(baseRed), r2Limbs) // base * R mod m

            for bit in stride(from: exponent.bitLength - 1, through: 0, by: -1) {
                acc = montMul(acc, acc)
                if exponent.testBit(bit) {
                    acc = montMul(acc, baseBar)
                }
            }
            return BigUInt(limbs: montMul(acc, onePadded))
        }

        private func pad(_ x: BigUInt) -> [UInt64] {
            if x.limbs.count == k { return x.limbs }
            var out = x.limbs
            if out.count < k {
                out.append(contentsOf: repeatElement(0, count: k - out.count))
            } else {
                out = Array(out.prefix(k))
            }
            return out
        }

        private func montMul(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
            var t = [UInt64](repeating: 0, count: 2 * k + 2)

            for i in 0..<k {
                var carry: UInt64 = 0
                let ai = a[i]
                for j in 0..<k {
                    let (hi, lo) = ai.multipliedFullWidth(by: b[j])
                    let (s1, c1) = lo.addingReportingOverflow(t[i + j])
                    let (s2, c2) = s1.addingReportingOverflow(carry)
                    t[i + j] = s2
                    carry = hi &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
                }
                t[i + k] = carry
            }

            for i in 0..<k {
                let u = t[i] &* mPrime
                var carry: UInt64 = 0
                for j in 0..<k {
                    let (hi, lo) = u.multipliedFullWidth(by: mLimbs[j])
                    let (s1, c1) = lo.addingReportingOverflow(t[i + j])
                    let (s2, c2) = s1.addingReportingOverflow(carry)
                    t[i + j] = s2
                    carry = hi &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
                }
                var pos = i + k
                while carry > 0 {
                    let (s, c) = t[pos].addingReportingOverflow(carry)
                    t[pos] = s
                    carry = c ? 1 : 0
                    pos += 1
                }
            }

            var res = Array(t[k..<(2 * k)])
            let overflow = t[2 * k] > 0
            if overflow || compareEqualLength(res, mLimbs) >= 0 {
                var borrow: UInt64 = 0
                for i in 0..<k {
                    let (d1, c1) = res[i].subtractingReportingOverflow(mLimbs[i])
                    let (d2, c2) = d1.subtractingReportingOverflow(borrow)
                    res[i] = d2
                    borrow = (c1 ? 1 : 0) + (c2 ? 1 : 0)
                }
            }
            return res
        }

        private func compareEqualLength(_ a: [UInt64], _ b: [UInt64]) -> Int {
            for i in stride(from: k - 1, through: 0, by: -1) where a[i] != b[i] {
                return a[i] < b[i] ? -1 : 1
            }
            return 0
        }
    }

    // MARK: - RFC 2409 / RFC 3526 Safe Primes & Diffie-Hellman Key Agreement

    /// RFC 2409 §6.2 1024-bit Oakley Group 2 (`diffie-hellman-group1-sha1`), `g = 2`.
    static let group1Prime = BigUInt(hex: """
        FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74
        020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437
        4FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED
        EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF
        """)

    /// RFC 3526 §3 2048-bit MODP Group 14 (`diffie-hellman-group14-sha256` / `diffie-hellman-group14-sha1`), `g = 2`.
    static let group14Prime = BigUInt(hex: """
        FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74
        020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437
        4FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED
        EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF05
        98DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB
        9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B
        E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF695581718
        3995497CEA956AE515D2261898FA051015728E5A8AACAA68FFFFFFFFFFFFFFFF
        """)

    /// RFC 3526 §5 4096-bit MODP Group 16 (`diffie-hellman-group16-sha512`), `g = 2`.
    static let group16Prime = BigUInt(hex: """
        FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74
        020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437
        4FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED
        EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF05
        98DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB
        9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B
        E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF695581718
        3995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D04507A33
        A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7
        ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864
        D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E2
        08E24FA074E5AB3143DB5BFCE0FD108E4B82D120A92108011A723C12A787E6D7
        88719A10BDBA5B2699C327186AF4E23C1A946834B6150BDA2583E9CA2AD44CE8
        DBBBC2DB04DE8EF92E8EFC141FBECAA6287C59474E6BC05D99B2964FA090C3A2
        233BA186515BE7ED1F612970CEE2D7AFB81BDD762170481CD0069127D5B05AA9
        93B4EA988D8FDDC186FFB7DC90A6C08F4DF435C934063199FFFFFFFFFFFFFFFF
        """)

    static func generateDHKeyPair(
        p: BigUInt,
        g: BigUInt,
        exponentByteCount: Int
    ) throws -> (privateExponent: BigUInt, publicE: Data) {
        guard p.bitLength >= 1024, p.bitLength <= 8192, p.isOdd else {
            throw SFTPError.keyExchangeFailed("Invalid DH prime bit length \(p.bitLength)")
        }
        let pMinusOne = BigUInt.subtract(p, .one)
        guard BigUInt.compare(g, .one) > 0, BigUInt.compare(g, pMinusOne) < 0 else {
            throw SFTPError.keyExchangeFailed("Invalid DH generator")
        }
        let mont = try MontgomeryModulus(p)
        for _ in 0..<8 {
            var raw = PlaintextSSHCipher.randomBytes(count: exponentByteCount)
            raw[raw.startIndex] |= 0x80
            var x = BigUInt(bigEndianBytes: raw)
            if BigUInt.compare(x, pMinusOne) >= 0 {
                x = BigUInt.modulo(x, by: pMinusOne)
            }
            guard BigUInt.compare(x, .one) > 0 else { continue }
            let e = mont.modPow(base: g, exponent: x)
            if BigUInt.compare(e, .one) > 0, BigUInt.compare(e, pMinusOne) < 0 {
                return (x, e.bigEndianBytes)
            }
        }
        throw SFTPError.keyExchangeFailed("Failed to generate valid DH ephemeral key")
    }

    static func computeDHSharedSecret(
        serverFBytes: Data,
        privateExponent: BigUInt,
        p: BigUInt
    ) throws -> Data {
        let f = BigUInt(bigEndianBytes: serverFBytes)
        let pMinusOne = BigUInt.subtract(p, .one)
        guard BigUInt.compare(f, .one) > 0, BigUInt.compare(f, pMinusOne) < 0 else {
            throw SFTPError.keyExchangeFailed("Rejected out-of-range DH server value f")
        }
        let mont = try MontgomeryModulus(p)
        let k = mont.modPow(base: f, exponent: privateExponent)
        guard BigUInt.compare(k, .one) > 0, BigUInt.compare(k, pMinusOne) < 0 else {
            throw SFTPError.keyExchangeFailed("Rejected degenerate DH shared secret K")
        }
        return k.bigEndianBytes
    }

    // MARK: - RFC 4253 §6.6 `ssh-dss` (DSA) Signature Verification & Signing

    static func verifyDSA(
        pBytes: Data,
        qBytes: Data,
        gBytes: Data,
        yBytes: Data,
        signatureRS: Data,
        message: Data
    ) throws -> Bool {
        let p = BigUInt(bigEndianBytes: pBytes)
        let q = BigUInt(bigEndianBytes: qBytes)
        let g = BigUInt(bigEndianBytes: gBytes)
        let y = BigUInt(bigEndianBytes: yBytes)

        let qByteLen = (q.bitLength + 7) / 8
        guard p.isOdd, q.isOdd,
              p.bitLength >= 512, p.bitLength <= 4096,
              (qByteLen == 20 || qByteLen == 32),
              signatureRS.count == qByteLen * 2 else {
            return false
        }

        let r = BigUInt(bigEndianBytes: signatureRS.prefix(qByteLen))
        let s = BigUInt(bigEndianBytes: signatureRS.suffix(qByteLen))
        guard !r.isZero, !s.isZero,
              BigUInt.compare(r, q) < 0,
              BigUInt.compare(s, q) < 0 else {
            return false
        }

        let sha1Digest = Data(Insecure.SHA1.hash(data: message))
        let z = BigUInt(bigEndianBytes: sha1Digest.prefix(min(sha1Digest.count, qByteLen)))

        let montQ = try MontgomeryModulus(q)
        let montP = try MontgomeryModulus(p)

        // Fermat's Little Theorem: w = s^(-1) mod q = s^(q - 2) mod q
        let qMinusTwo = BigUInt.subtract(q, .two)
        let w = montQ.modPow(base: s, exponent: qMinusTwo)
        let u1 = montQ.modMul(z, w)
        let u2 = montQ.modMul(r, w)

        let gu1 = montP.modPow(base: g, exponent: u1)
        let yu2 = montP.modPow(base: y, exponent: u2)
        let prodModP = montP.modMul(gu1, yu2)
        let v = BigUInt.modulo(prodModP, by: q)
        return v == r
    }

    static func signDSA(
        pBytes: Data,
        qBytes: Data,
        gBytes: Data,
        xBytes: Data,
        message: Data
    ) throws -> Data {
        let p = BigUInt(bigEndianBytes: pBytes)
        let q = BigUInt(bigEndianBytes: qBytes)
        let g = BigUInt(bigEndianBytes: gBytes)
        let x = BigUInt(bigEndianBytes: xBytes)

        let qByteLen = (q.bitLength + 7) / 8
        guard p.isOdd, q.isOdd,
              (qByteLen == 20 || qByteLen == 32),
              !x.isZero, BigUInt.compare(x, q) < 0 else {
            throw SFTPError.unsupportedKeyFormat("Invalid DSA private key parameters")
        }

        let sha1Digest = Data(Insecure.SHA1.hash(data: message))
        let z = BigUInt(bigEndianBytes: sha1Digest.prefix(min(sha1Digest.count, qByteLen)))

        let montQ = try MontgomeryModulus(q)
        let montP = try MontgomeryModulus(p)
        let qMinusOne = BigUInt.subtract(q, .one)
        let qMinusTwo = BigUInt.subtract(q, .two)

        for _ in 0..<16 {
            let kRaw = PlaintextSSHCipher.randomBytes(count: qByteLen + 8)
            var k = BigUInt.modulo(BigUInt(bigEndianBytes: kRaw), by: qMinusOne)
            k = BigUInt.addMod(k, .one, modulus: q)
            if k.isZero { continue }

            let gk = montP.modPow(base: g, exponent: k)
            let r = BigUInt.modulo(gk, by: q)
            if r.isZero { continue }

            let kInv = montQ.modPow(base: k, exponent: qMinusTwo)
            let xr = montQ.modMul(x, r)
            let zMod = BigUInt.modulo(z, by: q)
            let sum = BigUInt.addMod(zMod, xr, modulus: q)
            let s = montQ.modMul(kInv, sum)
            if s.isZero { continue }

            var out = Data(capacity: qByteLen * 2)
            out.append(r.bigEndianBytes(paddedTo: qByteLen))
            out.append(s.bigEndianBytes(paddedTo: qByteLen))
            return out
        }
        throw SFTPError.unsupportedKeyFormat("DSA signature generation failed")
    }
}
