import CryptoKit
import Foundation
import Security

/// Parsed SSH host public key with OpenSSH wire-format SHA-256 fingerprint and exchange-hash signature verification.
public struct SSHHostPublicKey: Sendable, Equatable {
    public let algorithm: String
    /// Raw SSH wire host-key blob (`string key_type || ...`), matching `known_hosts` base64 payload.
    public let rawWireBytes: Data
    /// Lowercase hex SHA-256 of `rawWireBytes` (byte-for-byte compatible with NIOSSH `hostKey.write` SHA-256 TOFU pins).
    public let sha256FingerprintHex: String

    public init(rawWireBytes: Data) throws {
        var r = SSHReader(data: rawWireBytes)
        let alg = try r.readString(maxLength: 128)
        self.algorithm = alg
        self.rawWireBytes = rawWireBytes
        self.sha256FingerprintHex = SHA256.hash(data: rawWireBytes)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    public func verify(signatureBlob: Data, over message: Data) throws -> Bool {
        var sr = SSHReader(data: signatureBlob)
        let sigAlg = try sr.readString(maxLength: 128)
        let sigBody = try sr.readDataString(maxLength: 16_384)

        var kr = SSHReader(data: rawWireBytes)
        let keyType = try kr.readString(maxLength: 128)

        switch keyType {
        case "ssh-ed25519":
            guard sigAlg == "ssh-ed25519" else { return false }
            let pubRaw = try kr.readDataString(maxLength: 64)
            let pub = try Curve25519.Signing.PublicKey(rawRepresentation: pubRaw)
            return pub.isValidSignature(sigBody, for: message)

        case "ecdsa-sha2-nistp256":
            guard sigAlg == "ecdsa-sha2-nistp256" else { return false }
            _ = try kr.readString(maxLength: 32) // "nistp256"
            let q = try kr.readDataString(maxLength: 256)
            let pub = try P256.Signing.PublicKey(x963Representation: q)
            let sig = try P256.Signing.ECDSASignature(rawRepresentation: Self.decodeECDSARawSig(sigBody, coordBytes: 32))
            return pub.isValidSignature(sig, for: message)

        case "ecdsa-sha2-nistp384":
            guard sigAlg == "ecdsa-sha2-nistp384" else { return false }
            _ = try kr.readString(maxLength: 32)
            let q = try kr.readDataString(maxLength: 256)
            let pub = try P384.Signing.PublicKey(x963Representation: q)
            let sig = try P384.Signing.ECDSASignature(rawRepresentation: Self.decodeECDSARawSig(sigBody, coordBytes: 48))
            return pub.isValidSignature(sig, for: message)

        case "ecdsa-sha2-nistp521":
            guard sigAlg == "ecdsa-sha2-nistp521" else { return false }
            _ = try kr.readString(maxLength: 32)
            let q = try kr.readDataString(maxLength: 256)
            let pub = try P521.Signing.PublicKey(x963Representation: q)
            let sig = try P521.Signing.ECDSASignature(rawRepresentation: Self.decodeECDSARawSig(sigBody, coordBytes: 66))
            return pub.isValidSignature(sig, for: message)

        case "ssh-rsa":
            let e = try kr.readPositiveMPInt()
            let n = try kr.readPositiveMPInt()
            let secAlg: SecKeyAlgorithm
            switch sigAlg {
            case "rsa-sha2-512": secAlg = .rsaSignatureMessagePKCS1v15SHA512
            case "rsa-sha2-256": secAlg = .rsaSignatureMessagePKCS1v15SHA256
            case "ssh-rsa":      secAlg = .rsaSignatureMessagePKCS1v15SHA1
            default: return false
            }
            let pkcs1Pub = DERBuilder.encodeRSAPublicKey(modulus: n, exponent: e)
            let attrs: [CFString: Any] = [
                kSecAttrKeyType: kSecAttrKeyTypeRSA,
                kSecAttrKeyClass: kSecAttrKeyClassPublic,
            ]
            var cfErr: Unmanaged<CFError>?
            guard let secKey = SecKeyCreateWithData(pkcs1Pub as CFData, attrs as CFDictionary, &cfErr) else {
                return false
            }
            return SecKeyVerifySignature(secKey, secAlg, message as CFData, sigBody as CFData, &cfErr)

        case "ssh-dss":
            guard sigAlg == "ssh-dss" else { return false }
            let p = try kr.readPositiveMPInt(maxLength: 1024)
            let q = try kr.readPositiveMPInt(maxLength: 64)
            let g = try kr.readPositiveMPInt(maxLength: 1024)
            let y = try kr.readPositiveMPInt(maxLength: 1024)
            return try SSHModMath.verifyDSA(
                pBytes: p,
                qBytes: q,
                gBytes: g,
                yBytes: y,
                signatureRS: sigBody,
                message: message
            )

        default:
            throw SFTPError.keyExchangeFailed("Unsupported host key type \(keyType)")
        }
    }

    private static func decodeECDSARawSig(_ sigBody: Data, coordBytes: Int) throws -> Data {
        var rReader = SSHReader(data: sigBody)
        let r = try rReader.readPositiveMPInt(maxLength: coordBytes + 2)
        let s = try rReader.readPositiveMPInt(maxLength: coordBytes + 2)
        guard r.count <= coordBytes, s.count <= coordBytes else {
            throw SFTPError.protocolError("ECDSA signature integer exceeds curve size")
        }
        var raw = Data(capacity: coordBytes * 2)
        if r.count < coordBytes { raw.append(Data(repeating: 0, count: coordBytes - r.count)) }
        raw.append(r)
        if s.count < coordBytes { raw.append(Data(repeating: 0, count: coordBytes - s.count)) }
        raw.append(s)
        return raw
    }
}

/// Pure-Swift 6 SSH user private key supporting Ed25519, ECDSA (P-256/384/521), and RSA (2048/3072/4096)
/// across OpenSSH `openssh-key-v1` (unencrypted & passphrase-encrypted) and PEM PKCS#1 / PKCS#8 / SEC1 formats.
public struct SSHPrivateKey: Sendable {
    public enum KeyKind: String, Sendable, Equatable {
        case ed25519
        case ecdsaP256
        case ecdsaP384
        case ecdsaP521
        case rsa
        case dsa
    }

    enum Backing: Sendable {
        case ed25519(Curve25519.Signing.PrivateKey)
        case ecdsaP256(P256.Signing.PrivateKey)
        case ecdsaP384(P384.Signing.PrivateKey)
        case ecdsaP521(P521.Signing.PrivateKey)
        case rsa(pkcs1PrivateDER: Data, modulus: Data, exponent: Data)
        case dsa(p: Data, q: Data, g: Data, y: Data, x: Data)
    }

    let backing: Backing
    public let kind: KeyKind

    init(backing: Backing) {
        self.backing = backing
        switch backing {
        case .ed25519: self.kind = .ed25519
        case .ecdsaP256: self.kind = .ecdsaP256
        case .ecdsaP384: self.kind = .ecdsaP384
        case .ecdsaP521: self.kind = .ecdsaP521
        case .rsa: self.kind = .rsa
        case .dsa: self.kind = .dsa
        }
    }

    /// Parses an OpenSSH (`BEGIN OPENSSH PRIVATE KEY`) or PEM (`BEGIN RSA/EC/PRIVATE KEY`) private key string.
    public static func parse(_ keyText: String, passphrase: String? = nil) throws -> SSHPrivateKey {
        let trimmed = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SFTPError.unsupportedKeyFormat("Empty SSH private key")
        }

        if trimmed.contains("-----BEGIN OPENSSH PRIVATE KEY-----") {
            let der = try extractPEMBody(
                from: trimmed,
                header: "-----BEGIN OPENSSH PRIVATE KEY-----",
                footer: "-----END OPENSSH PRIVATE KEY-----"
            )
            return try parseOpenSSHKeyV1(der, passphrase: passphrase)
        }
        if trimmed.contains("-----BEGIN RSA PRIVATE KEY-----") {
            if trimmed.contains("ENCRYPTED") {
                throw SFTPError.unsupportedKeyFormat("Legacy encrypted PEM RSA key requires OpenSSH format")
            }
            let der = try extractPEMBody(
                from: trimmed,
                header: "-----BEGIN RSA PRIVATE KEY-----",
                footer: "-----END RSA PRIVATE KEY-----"
            )
            return try parsePKCS1RSAPrivateDER(der)
        }
        if trimmed.contains("-----BEGIN DSA PRIVATE KEY-----") {
            if trimmed.contains("ENCRYPTED") {
                throw SFTPError.unsupportedKeyFormat("Legacy encrypted PEM DSA key requires OpenSSH format")
            }
            let der = try extractPEMBody(
                from: trimmed,
                header: "-----BEGIN DSA PRIVATE KEY-----",
                footer: "-----END DSA PRIVATE KEY-----"
            )
            return try parseOpenSSLDSAPrivateDER(der)
        }
        if trimmed.contains("-----BEGIN EC PRIVATE KEY-----") {
            if let p256 = try? P256.Signing.PrivateKey(pemRepresentation: trimmed) {
                return SSHPrivateKey(backing: .ecdsaP256(p256))
            }
            if let p384 = try? P384.Signing.PrivateKey(pemRepresentation: trimmed) {
                return SSHPrivateKey(backing: .ecdsaP384(p384))
            }
            if let p521 = try? P521.Signing.PrivateKey(pemRepresentation: trimmed) {
                return SSHPrivateKey(backing: .ecdsaP521(p521))
            }
            throw SFTPError.unsupportedKeyFormat("Unsupported SEC1 EC private key curve")
        }
        if trimmed.contains("-----BEGIN PRIVATE KEY-----") {
            if let p256 = try? P256.Signing.PrivateKey(pemRepresentation: trimmed) {
                return SSHPrivateKey(backing: .ecdsaP256(p256))
            }
            if let p384 = try? P384.Signing.PrivateKey(pemRepresentation: trimmed) {
                return SSHPrivateKey(backing: .ecdsaP384(p384))
            }
            if let p521 = try? P521.Signing.PrivateKey(pemRepresentation: trimmed) {
                return SSHPrivateKey(backing: .ecdsaP521(p521))
            }
            let der = try extractPEMBody(
                from: trimmed,
                header: "-----BEGIN PRIVATE KEY-----",
                footer: "-----END PRIVATE KEY-----"
            )
            if let pkcs8DSA = try? parsePKCS8DSAPrivateDER(der) {
                return pkcs8DSA
            }
            let inner = try DERBuilder.unwrapPKCS8PrivateKeyOctetString(der)
            if inner.count == 34,
               inner[inner.startIndex] == 0x04,
               inner[inner.startIndex + 1] == 0x20,
               let ed = try? Curve25519.Signing.PrivateKey(rawRepresentation: inner.suffix(32)) {
                return SSHPrivateKey(backing: .ed25519(ed))
            }
            return try parsePKCS1RSAPrivateDER(inner)
        }
        throw SFTPError.unsupportedKeyFormat("Unrecognized SSH private key format")
    }

    /// Preferred SSH signature algorithm name given server's RFC 8308 `server-sig-algs` advertisement.
    public func preferredAlgorithm(serverSigAlgs: [String]?) -> String {
        switch backing {
        case .ed25519:
            return "ssh-ed25519"
        case .ecdsaP256:
            return "ecdsa-sha2-nistp256"
        case .ecdsaP384:
            return "ecdsa-sha2-nistp384"
        case .ecdsaP521:
            return "ecdsa-sha2-nistp521"
        case .rsa:
            if let algs = serverSigAlgs, !algs.isEmpty {
                if algs.contains("rsa-sha2-512") { return "rsa-sha2-512" }
                if algs.contains("rsa-sha2-256") { return "rsa-sha2-256" }
                if algs.contains("ssh-rsa") { return "ssh-rsa" }
            }
            return "rsa-sha2-256"
        case .dsa:
            return "ssh-dss"
        }
    }

    /// Wire-encoded public key blob (`string key_type || ...`) sent in `SSH_MSG_USERAUTH_REQUEST`.
    public var publicKeyWireBlob: Data {
        var w = SSHWriter(capacity: 256)
        switch backing {
        case .ed25519(let k):
            w.writeString("ssh-ed25519")
            w.writeDataString(k.publicKey.rawRepresentation)
        case .ecdsaP256(let k):
            w.writeString("ecdsa-sha2-nistp256")
            w.writeString("nistp256")
            w.writeDataString(k.publicKey.x963Representation)
        case .ecdsaP384(let k):
            w.writeString("ecdsa-sha2-nistp384")
            w.writeString("nistp384")
            w.writeDataString(k.publicKey.x963Representation)
        case .ecdsaP521(let k):
            w.writeString("ecdsa-sha2-nistp521")
            w.writeString("nistp521")
            w.writeDataString(k.publicKey.x963Representation)
        case .rsa(_, let n, let e):
            // Per RFC 8332 §3, the public key blob type remains "ssh-rsa" even when signing with "rsa-sha2-256/512".
            w.writeString("ssh-rsa")
            w.writeMPInt(e)
            w.writeMPInt(n)
        case .dsa(let p, let q, let g, let y, _):
            w.writeString("ssh-dss")
            w.writeMPInt(p)
            w.writeMPInt(q)
            w.writeMPInt(g)
            w.writeMPInt(y)
        }
        return w.data
    }

    /// Signs `SSH_MSG_USERAUTH_REQUEST` signable payload and returns the complete SSH signature blob.
    public func sign(payload: Data, algorithm: String) throws -> Data {
        var sigWriter = SSHWriter(capacity: 256)
        switch backing {
        case .ed25519(let k):
            let raw = try k.signature(for: payload)
            sigWriter.writeString("ssh-ed25519")
            sigWriter.writeDataString(raw)

        case .ecdsaP256(let k):
            let sig = try k.signature(for: payload).rawRepresentation
            sigWriter.writeString("ecdsa-sha2-nistp256")
            sigWriter.writeDataString(Self.encodeECDSAMPInts(sig, half: 32))

        case .ecdsaP384(let k):
            let sig = try k.signature(for: payload).rawRepresentation
            sigWriter.writeString("ecdsa-sha2-nistp384")
            sigWriter.writeDataString(Self.encodeECDSAMPInts(sig, half: 48))

        case .ecdsaP521(let k):
            let sig = try k.signature(for: payload).rawRepresentation
            sigWriter.writeString("ecdsa-sha2-nistp521")
            sigWriter.writeDataString(Self.encodeECDSAMPInts(sig, half: 66))

        case .rsa(let pkcs1DER, _, _):
            let secAlg: SecKeyAlgorithm
            switch algorithm {
            case "rsa-sha2-512": secAlg = .rsaSignatureMessagePKCS1v15SHA512
            case "rsa-sha2-256": secAlg = .rsaSignatureMessagePKCS1v15SHA256
            case "ssh-rsa":      secAlg = .rsaSignatureMessagePKCS1v15SHA1
            default:
                throw SFTPError.unsupportedKeyFormat("Unsupported RSA signature algorithm \(algorithm)")
            }
            let attrs: [CFString: Any] = [
                kSecAttrKeyType: kSecAttrKeyTypeRSA,
                kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            ]
            var cfErr: Unmanaged<CFError>?
            guard let secKey = SecKeyCreateWithData(pkcs1DER as CFData, attrs as CFDictionary, &cfErr),
                  let rawSig = SecKeyCreateSignature(secKey, secAlg, payload as CFData, &cfErr) as Data? else {
                throw SFTPError.unsupportedKeyFormat("SecKey RSA signing failed")
            }
            sigWriter.writeString(algorithm)
            sigWriter.writeDataString(rawSig)

        case .dsa(let p, let q, let g, _, let x):
            guard algorithm == "ssh-dss" else {
                throw SFTPError.unsupportedKeyFormat("Unsupported DSA signature algorithm \(algorithm)")
            }
            let rawSig = try SSHModMath.signDSA(pBytes: p, qBytes: q, gBytes: g, xBytes: x, message: payload)
            sigWriter.writeString("ssh-dss")
            sigWriter.writeDataString(rawSig)
        }
        return sigWriter.data
    }

    private static func encodeECDSAMPInts(_ raw: Data, half: Int) -> Data {
        var inner = SSHWriter(capacity: half * 2 + 12)
        inner.writeMPInt(raw.prefix(half))
        inner.writeMPInt(raw.suffix(half))
        return inner.data
    }

    // MARK: - OpenSSH `openssh-key-v1` & PKCS#1 Parsers

    private static func extractPEMBody(from pem: String, header: String, footer: String) throws -> Data {
        guard let hRange = pem.range(of: header),
              let fRange = pem.range(of: footer),
              hRange.upperBound < fRange.lowerBound else {
            throw SFTPError.unsupportedKeyFormat("Malformed PEM boundaries")
        }
        let b64 = pem[hRange.upperBound..<fRange.lowerBound]
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        guard let decoded = Data(base64Encoded: b64) else {
            throw SFTPError.unsupportedKeyFormat("Invalid Base64 in SSH private key")
        }
        return decoded
    }

    private static func parseOpenSSHKeyV1(_ raw: Data, passphrase: String?) throws -> SSHPrivateKey {
        let magic = Data("openssh-key-v1\0".utf8)
        guard raw.count > magic.count, raw.prefix(magic.count) == magic else {
            throw SFTPError.unsupportedKeyFormat("Missing openssh-key-v1 magic header")
        }
        var r = SSHReader(data: raw.subdata(in: magic.count..<raw.count))
        let cipherName = try r.readString(maxLength: 64)
        let kdfName = try r.readString(maxLength: 64)
        let kdfOptions = try r.readDataString(maxLength: 4096)
        let numKeys = try r.readUInt32()
        guard numKeys >= 1 else {
            throw SFTPError.unsupportedKeyFormat("OpenSSH key container holds 0 keys")
        }
        for _ in 0..<numKeys {
            _ = try r.readDataString(maxLength: 16_384) // public key blob
        }
        let encryptedPrivate = try r.readDataString(maxLength: 262_144)

        let privateBlock: Data
        if cipherName == "none" {
            privateBlock = encryptedPrivate
        } else {
            guard let passphrase, !passphrase.isEmpty else {
                throw SFTPError.invalidPassphrase
            }
            guard kdfName == "bcrypt" else {
                throw SFTPError.unsupportedKeyFormat("Unsupported OpenSSH KDF \(kdfName)")
            }
            var kr = SSHReader(data: kdfOptions)
            let salt = try kr.readDataString(maxLength: 256)
            let rounds = Int(try kr.readUInt32())

            switch cipherName {
            case "aes256-ctr":
                let keyAndIV = try BcryptPBKDF.deriveKey(passphrase: passphrase, salt: salt, outputLength: 32 + 16, rounds: rounds)
                privateBlock = try AESBlockContext.decryptAESCTR(ciphertext: encryptedPrivate, key: keyAndIV.prefix(32), iv: keyAndIV.suffix(16))
            case "aes192-ctr":
                let keyAndIV = try BcryptPBKDF.deriveKey(passphrase: passphrase, salt: salt, outputLength: 24 + 16, rounds: rounds)
                privateBlock = try AESBlockContext.decryptAESCTR(ciphertext: encryptedPrivate, key: keyAndIV.prefix(24), iv: keyAndIV.suffix(16))
            case "aes128-ctr":
                let keyAndIV = try BcryptPBKDF.deriveKey(passphrase: passphrase, salt: salt, outputLength: 16 + 16, rounds: rounds)
                privateBlock = try AESBlockContext.decryptAESCTR(ciphertext: encryptedPrivate, key: keyAndIV.prefix(16), iv: keyAndIV.suffix(16))
            case "aes256-cbc":
                let keyAndIV = try BcryptPBKDF.deriveKey(passphrase: passphrase, salt: salt, outputLength: 32 + 16, rounds: rounds)
                privateBlock = try AESBlockContext.decryptAESCBC(ciphertext: encryptedPrivate, key: keyAndIV.prefix(32), iv: keyAndIV.suffix(16))
            case "aes192-cbc":
                let keyAndIV = try BcryptPBKDF.deriveKey(passphrase: passphrase, salt: salt, outputLength: 24 + 16, rounds: rounds)
                privateBlock = try AESBlockContext.decryptAESCBC(ciphertext: encryptedPrivate, key: keyAndIV.prefix(24), iv: keyAndIV.suffix(16))
            case "aes128-cbc":
                let keyAndIV = try BcryptPBKDF.deriveKey(passphrase: passphrase, salt: salt, outputLength: 16 + 16, rounds: rounds)
                privateBlock = try AESBlockContext.decryptAESCBC(ciphertext: encryptedPrivate, key: keyAndIV.prefix(16), iv: keyAndIV.suffix(16))
            default:
                throw SFTPError.unsupportedKeyFormat("Unsupported OpenSSH key cipher \(cipherName)")
            }
        }

        var pr = SSHReader(data: privateBlock)
        let check1 = try pr.readUInt32()
        let check2 = try pr.readUInt32()
        guard check1 == check2 else {
            throw cipherName == "none"
                ? SFTPError.unsupportedKeyFormat("Corrupted OpenSSH private key checkint")
                : SFTPError.invalidPassphrase
        }

        let keyType = try pr.readString(maxLength: 64)
        switch keyType {
        case "ssh-ed25519":
            let pub = try pr.readDataString(maxLength: 64)
            let privAndPub = try pr.readDataString(maxLength: 128)
            guard pub.count == 32, privAndPub.count == 64 else {
                throw SFTPError.unsupportedKeyFormat("Invalid Ed25519 OpenSSH key lengths")
            }
            let seed = privAndPub.prefix(32)
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            return SSHPrivateKey(backing: .ed25519(key))

        case "ecdsa-sha2-nistp256":
            _ = try pr.readString(maxLength: 32)
            _ = try pr.readDataString(maxLength: 256) // Q
            let d = try pr.readPositiveMPInt(maxLength: 64)
            let paddedD = Self.leftPad(d, to: 32)
            let key = try P256.Signing.PrivateKey(rawRepresentation: paddedD)
            return SSHPrivateKey(backing: .ecdsaP256(key))

        case "ecdsa-sha2-nistp384":
            _ = try pr.readString(maxLength: 32)
            _ = try pr.readDataString(maxLength: 256)
            let d = try pr.readPositiveMPInt(maxLength: 64)
            let paddedD = Self.leftPad(d, to: 48)
            let key = try P384.Signing.PrivateKey(rawRepresentation: paddedD)
            return SSHPrivateKey(backing: .ecdsaP384(key))

        case "ecdsa-sha2-nistp521":
            _ = try pr.readString(maxLength: 32)
            _ = try pr.readDataString(maxLength: 256)
            let d = try pr.readPositiveMPInt(maxLength: 80)
            let paddedD = Self.leftPad(d, to: 66)
            let key = try P521.Signing.PrivateKey(rawRepresentation: paddedD)
            return SSHPrivateKey(backing: .ecdsaP521(key))

        case "ssh-rsa":
            let n = try pr.readPositiveMPInt()
            let e = try pr.readPositiveMPInt()
            let d = try pr.readPositiveMPInt()
            let iqmp = try pr.readPositiveMPInt()
            let p = try pr.readPositiveMPInt()
            let q = try pr.readPositiveMPInt()
            let dmp1 = BigNat.modulo(d, by: BigNat.subtractOne(p))
            let dmq1 = BigNat.modulo(d, by: BigNat.subtractOne(q))
            let pkcs1 = DERBuilder.encodeRSAPrivateKey(
                n: n, e: e, d: d, p: p, q: q, dmp1: dmp1, dmq1: dmq1, iqmp: iqmp
            )
            try validateRSASecKey(pkcs1)
            return SSHPrivateKey(backing: .rsa(pkcs1PrivateDER: pkcs1, modulus: n, exponent: e))

        case "ssh-dss":
            let p = try pr.readPositiveMPInt(maxLength: 1024)
            let q = try pr.readPositiveMPInt(maxLength: 64)
            let g = try pr.readPositiveMPInt(maxLength: 1024)
            let y = try pr.readPositiveMPInt(maxLength: 1024)
            let x = try pr.readPositiveMPInt(maxLength: 64)
            return SSHPrivateKey(backing: .dsa(p: p, q: q, g: g, y: y, x: x))

        default:
            throw SFTPError.unsupportedKeyFormat("Unsupported OpenSSH key type \(keyType)")
        }
    }

    private static func parseOpenSSLDSAPrivateDER(_ der: Data) throws -> SSHPrivateKey {
        var off = 0
        let seq = try DERBuilder.readTLV(der, offset: &off)
        guard seq.tag == 0x30 else { throw SFTPError.unsupportedKeyFormat("Expected OpenSSL DSA SEQUENCE") }
        var inner = 0
        _ = try DERBuilder.readTLV(seq.value, offset: &inner) // version (0)
        let pTLV = try DERBuilder.readTLV(seq.value, offset: &inner)
        let qTLV = try DERBuilder.readTLV(seq.value, offset: &inner)
        let gTLV = try DERBuilder.readTLV(seq.value, offset: &inner)
        let yTLV = try DERBuilder.readTLV(seq.value, offset: &inner)
        let xTLV = try DERBuilder.readTLV(seq.value, offset: &inner)
        guard pTLV.tag == 0x02, qTLV.tag == 0x02, gTLV.tag == 0x02, yTLV.tag == 0x02, xTLV.tag == 0x02 else {
            throw SFTPError.unsupportedKeyFormat("Expected DSA DER INTEGER parameters")
        }
        return SSHPrivateKey(backing: .dsa(
            p: Data(pTLV.value.drop(while: { $0 == 0 })),
            q: Data(qTLV.value.drop(while: { $0 == 0 })),
            g: Data(gTLV.value.drop(while: { $0 == 0 })),
            y: Data(yTLV.value.drop(while: { $0 == 0 })),
            x: Data(xTLV.value.drop(while: { $0 == 0 }))
        ))
    }

    private static func parsePKCS8DSAPrivateDER(_ der: Data) throws -> SSHPrivateKey {
        // id-dsa OID: 1.2.840.10040.4.1 -> 06 07 2A 86 48 CE 38 04 01
        let dsaOIDValue = Data([0x2A, 0x86, 0x48, 0xCE, 0x38, 0x04, 0x01])
        var off = 0
        let seq = try DERBuilder.readTLV(der, offset: &off)
        guard seq.tag == 0x30 else { throw SFTPError.unsupportedKeyFormat("Not PKCS#8") }
        var inner = 0
        _ = try DERBuilder.readTLV(seq.value, offset: &inner) // version
        let algSeq = try DERBuilder.readTLV(seq.value, offset: &inner)
        guard algSeq.tag == 0x30 else { throw SFTPError.unsupportedKeyFormat("Missing AlgorithmIdentifier") }
        var algOff = 0
        let oid = try DERBuilder.readTLV(algSeq.value, offset: &algOff)
        guard oid.tag == 0x06, oid.value == dsaOIDValue else {
            throw SFTPError.unsupportedKeyFormat("Not PKCS#8 DSA")
        }
        let paramsSeq = try DERBuilder.readTLV(algSeq.value, offset: &algOff)
        guard paramsSeq.tag == 0x30 else { throw SFTPError.unsupportedKeyFormat("Missing DSAParameters") }
        var pOff = 0
        let pTLV = try DERBuilder.readTLV(paramsSeq.value, offset: &pOff)
        let qTLV = try DERBuilder.readTLV(paramsSeq.value, offset: &pOff)
        let gTLV = try DERBuilder.readTLV(paramsSeq.value, offset: &pOff)
        let oct = try DERBuilder.readTLV(seq.value, offset: &inner)
        guard oct.tag == 0x04 else { throw SFTPError.unsupportedKeyFormat("Missing PKCS#8 OCTET STRING") }
        var xOff = 0
        let xTLV = try DERBuilder.readTLV(oct.value, offset: &xOff)
        guard pTLV.tag == 0x02, qTLV.tag == 0x02, gTLV.tag == 0x02, xTLV.tag == 0x02 else {
            throw SFTPError.unsupportedKeyFormat("Invalid PKCS#8 DSA INTEGERs")
        }
        let p = Data(pTLV.value.drop(while: { $0 == 0 }))
        let q = Data(qTLV.value.drop(while: { $0 == 0 }))
        let g = Data(gTLV.value.drop(while: { $0 == 0 }))
        let x = Data(xTLV.value.drop(while: { $0 == 0 }))
        let montP = try SSHModMath.MontgomeryModulus(SSHModMath.BigUInt(bigEndianBytes: p))
        let y = montP.modPow(
            base: SSHModMath.BigUInt(bigEndianBytes: g),
            exponent: SSHModMath.BigUInt(bigEndianBytes: x)
        ).bigEndianBytes
        return SSHPrivateKey(backing: .dsa(p: p, q: q, g: g, y: y, x: x))
    }

    private static func parsePKCS1RSAPrivateDER(_ der: Data) throws -> SSHPrivateKey {
        let (n, e) = try DERBuilder.extractRSAModulusAndExponentFromPKCS1Private(der)
        try validateRSASecKey(der)
        return SSHPrivateKey(backing: .rsa(pkcs1PrivateDER: der, modulus: n, exponent: e))
    }

    private static func validateRSASecKey(_ pkcs1DER: Data) throws {
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        ]
        var cfErr: Unmanaged<CFError>?
        guard SecKeyCreateWithData(pkcs1DER as CFData, attrs as CFDictionary, &cfErr) != nil else {
            throw SFTPError.unsupportedKeyFormat("Invalid RSA private key parameters")
        }
    }

    private static func leftPad(_ data: Data, to count: Int) -> Data {
        if data.count >= count { return data.suffix(count) }
        var out = Data(repeating: 0, count: count - data.count)
        out.append(data)
        return out
    }
}

/// Minimal DER ASN.1 builder/reader + pure-Swift unsigned big-int modulo for zero-BigInt RSA CRT parameters.
enum DERBuilder {
    static func encodeLength(_ len: Int) -> Data {
        if len < 0x80 {
            return Data([UInt8(len)])
        } else if len <= 0xFF {
            return Data([0x81, UInt8(len)])
        } else if len <= 0xFFFF {
            return Data([0x82, UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
        } else {
            return Data([0x83, UInt8((len >> 16) & 0xFF), UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
        }
    }

    static func encodeInteger(_ unsignedBE: Data) -> Data {
        let stripped = unsignedBE.drop(while: { $0 == 0 })
        var body = Data()
        if stripped.isEmpty {
            body.append(0x00)
        } else {
            if let first = stripped.first, (first & 0x80) != 0 {
                body.append(0x00)
            }
            body.append(contentsOf: stripped)
        }
        var out = Data([0x02])
        out.append(encodeLength(body.count))
        out.append(body)
        return out
    }

    static func encodeSequence(_ elements: [Data]) -> Data {
        let total = elements.reduce(0) { $0 + $1.count }
        var body = Data(capacity: total)
        for el in elements { body.append(el) }
        var out = Data([0x30])
        out.append(encodeLength(body.count))
        out.append(body)
        return out
    }

    static func encodeRSAPublicKey(modulus: Data, exponent: Data) -> Data {
        encodeSequence([encodeInteger(modulus), encodeInteger(exponent)])
    }

    static func encodeRSAPrivateKey(
        n: Data, e: Data, d: Data, p: Data, q: Data, dmp1: Data, dmq1: Data, iqmp: Data
    ) -> Data {
        encodeSequence([
            encodeInteger(Data([0])),
            encodeInteger(n),
            encodeInteger(e),
            encodeInteger(d),
            encodeInteger(p),
            encodeInteger(q),
            encodeInteger(dmp1),
            encodeInteger(dmq1),
            encodeInteger(iqmp),
        ])
    }

    static func readTLV(_ data: Data, offset: inout Int) throws -> (tag: UInt8, value: Data) {
        guard offset + 2 <= data.count else {
            throw SFTPError.unsupportedKeyFormat("Truncated ASN.1 DER")
        }
        let s = data.startIndex
        let tag = data[s + offset]
        offset += 1
        let firstLen = Int(data[s + offset])
        offset += 1
        var len = 0
        if (firstLen & 0x80) == 0 {
            len = firstLen
        } else {
            let countBytes = firstLen & 0x7F
            guard countBytes >= 1, countBytes <= 4, offset + countBytes <= data.count else {
                throw SFTPError.unsupportedKeyFormat("Invalid ASN.1 DER length")
            }
            for _ in 0..<countBytes {
                len = (len << 8) | Int(data[s + offset])
                offset += 1
            }
        }
        guard len >= 0, offset + len <= data.count else {
            throw SFTPError.unsupportedKeyFormat("ASN.1 DER element overflows buffer")
        }
        let val = data.subdata(in: (s + offset)..<(s + offset + len))
        offset += len
        return (tag, val)
    }

    static func extractRSAModulusAndExponentFromPKCS1Private(_ der: Data) throws -> (modulus: Data, exponent: Data) {
        var off = 0
        let seq = try readTLV(der, offset: &off)
        guard seq.tag == 0x30 else { throw SFTPError.unsupportedKeyFormat("Expected PKCS#1 SEQUENCE") }
        var inner = 0
        _ = try readTLV(seq.value, offset: &inner) // version
        let nTLV = try readTLV(seq.value, offset: &inner)
        let eTLV = try readTLV(seq.value, offset: &inner)
        guard nTLV.tag == 0x02, eTLV.tag == 0x02 else {
            throw SFTPError.unsupportedKeyFormat("Expected PKCS#1 INTEGERs")
        }
        return (Data(nTLV.value.drop(while: { $0 == 0 })), Data(eTLV.value.drop(while: { $0 == 0 })))
    }

    static func unwrapPKCS8PrivateKeyOctetString(_ der: Data) throws -> Data {
        var off = 0
        let seq = try readTLV(der, offset: &off)
        guard seq.tag == 0x30 else { throw SFTPError.unsupportedKeyFormat("Expected PKCS#8 SEQUENCE") }
        var inner = 0
        _ = try readTLV(seq.value, offset: &inner) // version
        _ = try readTLV(seq.value, offset: &inner) // AlgorithmIdentifier
        let oct = try readTLV(seq.value, offset: &inner)
        guard oct.tag == 0x04 else { throw SFTPError.unsupportedKeyFormat("Expected PKCS#8 OCTET STRING") }
        return oct.value
    }
}

/// Pure-Swift big-endian unsigned integer subtraction-by-1 and bitwise modulo for RSA CRT (`d mod (p - 1)`).
enum BigNat {
    static func subtractOne(_ be: Data) -> Data {
        var bytes = Array(be.drop(while: { $0 == 0 }))
        guard !bytes.isEmpty else { return Data([0]) }
        var idx = bytes.count - 1
        while idx >= 0 {
            if bytes[idx] > 0 {
                bytes[idx] -= 1
                break
            } else {
                bytes[idx] = 0xFF
                if idx == 0 { break }
                idx -= 1
            }
        }
        let trimmed = bytes.drop(while: { $0 == 0 })
        return trimmed.isEmpty ? Data([0]) : Data(trimmed)
    }

    static func modulo(_ dividend: Data, by divisor: Data) -> Data {
        let a = Array(dividend.drop(while: { $0 == 0 }))
        let m = Array(divisor.drop(while: { $0 == 0 }))
        guard !m.isEmpty, !a.isEmpty else { return Data([0]) }

        // Bit-by-bit shift-and-subtract modulo over big-endian byte array (~4096 iterations max, < 0.2 ms)
        var rem = [UInt8]()
        rem.reserveCapacity(m.count + 1)

        for byte in a {
            for bitShift in stride(from: 7, through: 0, by: -1) {
                let bit = (byte >> bitShift) & 1
                var carry = bit
                if !rem.isEmpty {
                    for i in stride(from: rem.count - 1, through: 0, by: -1) {
                        let nextCarry = (rem[i] >> 7) & 1
                        rem[i] = (rem[i] << 1) | carry
                        carry = nextCarry
                    }
                }
                if carry != 0 {
                    rem.insert(carry, at: 0)
                }
                while rem.first == 0 {
                    rem.removeFirst()
                }
                if compare(rem, m) >= 0 {
                    subtractInPlace(&rem, m)
                }
            }
        }
        return rem.isEmpty ? Data([0]) : Data(rem)
    }

    private static func compare(_ a: [UInt8], _ b: [UInt8]) -> Int {
        if a.count != b.count { return a.count < b.count ? -1 : 1 }
        for (x, y) in zip(a, b) where x != y {
            return x < y ? -1 : 1
        }
        return 0
    }

    private static func subtractInPlace(_ a: inout [UInt8], _ b: [UInt8]) {
        var borrow: Int = 0
        let diffLen = a.count - b.count
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            let bi = i - diffLen >= 0 ? Int(b[i - diffLen]) : 0
            var cur = Int(a[i]) - bi - borrow
            if cur < 0 {
                cur += 256
                borrow = 1
            } else {
                borrow = 0
            }
            a[i] = UInt8(cur)
        }
        while a.first == 0 {
            a.removeFirst()
        }
    }
}
