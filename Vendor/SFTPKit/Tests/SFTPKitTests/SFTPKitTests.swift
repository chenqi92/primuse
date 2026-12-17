import CryptoKit
import Darwin
import Foundation
import Testing
@testable import SFTPKit

@Suite("SFTPKit Pure-Swift 6 Crypto, Key Parsing, Transport & Live NAS Matrix")
struct SFTPKitTests {
    @Test("SSH wire MPInt, string, and SFTPStatusError NSPOSIXErrorDomain bridging")
    func wireAndErrorBridging() throws {
        var w = SSHWriter()
        w.writeMPInt(Data([0x00, 0x00, 0x80, 0x01]))
        w.writeMPInt(Data([0x7F, 0xFF]))
        w.writeMPInt(Data([0x00]))
        w.writeNameList(["curve25519-sha256", "ext-info-c"])

        var r = SSHReader(data: w.data)
        #expect(try r.readPositiveMPInt() == Data([0x80, 0x01]))
        #expect(try r.readPositiveMPInt() == Data([0x7F, 0xFF]))
        #expect(try r.readPositiveMPInt() == Data())
        #expect(try r.readNameList() == ["curve25519-sha256", "ext-info-c"])
        #expect(r.isAtEnd)

        let noSuch = SFTPStatusError(code: .noSuchFile, message: "No such file") as NSError
        #expect(noSuch.domain == NSPOSIXErrorDomain)
        #expect(noSuch.code == Int(ENOENT))

        let denied = SFTPStatusError(code: .permissionDenied, message: "Denied") as NSError
        #expect(denied.domain == NSPOSIXErrorDomain)
        #expect(denied.code == Int(EACCES))

        // Socket (0o140755) must NOT be misclassified as directory (0o040755) even though bit 0o040000 is set!
        let socketEntry = SFTPDirectoryEntry(
            filename: "rpc.sock",
            longname: "srwxr-xr-x 1 root root 0 rpc.sock",
            attributes: .init(permissions: 0o140755)
        )
        #expect(!socketEntry.isDirectory)

        let dirEntry = SFTPDirectoryEntry(
            filename: "Music",
            longname: "drwxr-xr-x 2 root root 4096 Music",
            attributes: .init(permissions: 0o040755)
        )
        #expect(dirEntry.isDirectory)
    }

    @Test("AES-GCM, AES-CTR EtM, and AES-CTR standard packet cipher roundtrips")
    func packetCiphersRoundtrip() throws {
        let key16 = Data((0..<16).map(UInt8.init))
        let iv16 = Data((16..<32).map(UInt8.init))
        let macKey = Data((32..<96).map(UInt8.init))

        let payloads = [
            Data([5, 0, 0, 0, 12]) + Data("ssh-userauth".utf8),
            Data((0..<4099).map { UInt8($0 & 0xFF) }),
        ]

        // 1. AES-128-GCM
        let gcmEnc = try AESGCMSSHCipher(keyData: key16, initialIV: iv16.prefix(12))
        let gcmDec = try AESGCMSSHCipher(keyData: key16, initialIV: iv16.prefix(12))
        for (idx, p) in payloads.enumerated() {
            let wire = try gcmEnc.encryptPacket(payload: p, sequenceNumber: UInt32(idx))
            // Partial feed returns nil without corrupting nonce state!
            let partial = try gcmDec.decryptPacket(from: wire.prefix(10), sequenceNumber: UInt32(idx))
            #expect(partial == nil)
            let full = try gcmDec.decryptPacket(from: wire, sequenceNumber: UInt32(idx))
            #expect(full?.payload == p)
            #expect(full?.consumed == wire.count)
        }

        // 2. AES-128-CTR + HMAC-SHA256-EtM (OpenSSH)
        let etmEnc = try AESCTRSSHCipher(keyData: key16, initialIV: iv16, macKeyData: macKey, macAlgorithm: .hmacSHA256(etm: true))
        let etmDec = try AESCTRSSHCipher(keyData: key16, initialIV: iv16, macKeyData: macKey, macAlgorithm: .hmacSHA256(etm: true))
        for (idx, p) in payloads.enumerated() {
            let wire = try etmEnc.encryptPacket(payload: p, sequenceNumber: UInt32(idx))
            let full = try etmDec.decryptPacket(from: wire, sequenceNumber: UInt32(idx))
            #expect(full?.payload == p)
            #expect(full?.consumed == wire.count)
        }

        // 3. AES-128-CTR + HMAC-SHA256 standard Encrypt-and-MAC (Dropbear)
        let stdEnc = try AESCTRSSHCipher(keyData: key16, initialIV: iv16, macKeyData: macKey, macAlgorithm: .hmacSHA256(etm: false))
        let stdDec = try AESCTRSSHCipher(keyData: key16, initialIV: iv16, macKeyData: macKey, macAlgorithm: .hmacSHA256(etm: false))
        for (idx, p) in payloads.enumerated() {
            let wire = try stdEnc.encryptPacket(payload: p, sequenceNumber: UInt32(idx))
            // Test partial arrival after 16-byte first block decrypts length!
            #expect(try stdDec.decryptPacket(from: wire.prefix(20), sequenceNumber: UInt32(idx)) == nil)
            let full = try stdDec.decryptPacket(from: wire, sequenceNumber: UInt32(idx))
            #expect(full?.payload == p)
            #expect(full?.consumed == wire.count)
        }

        // 4. Chained-IV 3DES-CBC (8-byte block, 24-byte key) + HMAC-SHA1 standard & EtM
        let key24 = Data((0..<24).map { UInt8(($0 * 7 + 3) & 0xFF) })
        for etm in [false, true] {
            let desEnc = try CBCSSHCipher(
                operation: 0, // kCCEncrypt
                kind: .tripleDES,
                keyData: key24,
                initialIV: iv16.prefix(8),
                macKeyData: macKey,
                macAlgorithm: .hmacSHA1(etm: etm)
            )
            let desDec = try CBCSSHCipher(
                operation: 1, // kCCDecrypt
                kind: .tripleDES,
                keyData: key24,
                initialIV: iv16.prefix(8),
                macKeyData: macKey,
                macAlgorithm: .hmacSHA1(etm: etm)
            )
            for (idx, p) in payloads.enumerated() {
                let wire = try desEnc.encryptPacket(payload: p, sequenceNumber: UInt32(idx))
                // Partial 18-byte arrival must preserve chained CBC IV state!
                #expect(try desDec.decryptPacket(from: wire.prefix(18), sequenceNumber: UInt32(idx)) == nil)
                let full = try desDec.decryptPacket(from: wire, sequenceNumber: UInt32(idx))
                #expect(full?.payload == p)
                #expect(full?.consumed == wire.count)
            }
        }

        // 5. Chained-IV AES-256-CBC + HMAC-SHA1
        let key32 = Data((0..<32).map { UInt8(($0 * 13 + 5) & 0xFF) })
        let aesCBCEnc = try CBCSSHCipher(
            operation: 0,
            kind: .aes256,
            keyData: key32,
            initialIV: iv16,
            macKeyData: macKey,
            macAlgorithm: .hmacSHA1(etm: false)
        )
        let aesCBCDec = try CBCSSHCipher(
            operation: 1,
            kind: .aes256,
            keyData: key32,
            initialIV: iv16,
            macKeyData: macKey,
            macAlgorithm: .hmacSHA1(etm: false)
        )
        for (idx, p) in payloads.enumerated() {
            let wire = try aesCBCEnc.encryptPacket(payload: p, sequenceNumber: UInt32(idx))
            #expect(try aesCBCDec.decryptPacket(from: wire.prefix(24), sequenceNumber: UInt32(idx)) == nil)
            let full = try aesCBCDec.decryptPacket(from: wire, sequenceNumber: UInt32(idx))
            #expect(full?.payload == p)
            #expect(full?.consumed == wire.count)
        }
    }

    @Test("Pure-Swift Montgomery DH Group 1/14/16 key agreement and ssh-dss (DSA) OpenSSH/PEM/PKCS#8 sign & verify")
    func dhGroupsAndDSASignVerify() throws {
        // 1. Two-party DH key agreement across RFC 2409 Group 1 (1024-bit), Group 14 (2048-bit), and Group 16 (4096-bit)
        for (prime, expBytes) in [
            (SSHModMath.group1Prime, 32),
            (SSHModMath.group14Prime, 32),
            (SSHModMath.group16Prime, 64),
        ] {
            let alice = try SSHModMath.generateDHKeyPair(p: prime, g: .two, exponentByteCount: expBytes)
            let bob = try SSHModMath.generateDHKeyPair(p: prime, g: .two, exponentByteCount: expBytes)
            let kAlice = try SSHModMath.computeDHSharedSecret(serverFBytes: bob.publicE, privateExponent: alice.privateExponent, p: prime)
            let kBob = try SSHModMath.computeDHSharedSecret(serverFBytes: alice.publicE, privateExponent: bob.privateExponent, p: prime)
            #expect(kAlice == kBob)
            #expect(!kAlice.isEmpty)
        }

        // 2. Real OpenSSL-generated 1024-bit DSA key (PEM traditional + PKCS#8) -> sign & verify ssh-dss
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sftpkit-dsa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let paramPath = tmp.appendingPathComponent("dsaparam.pem")
        let dsaPemPath = tmp.appendingPathComponent("id_dsa_pem")
        let dsaPkcs8Path = tmp.appendingPathComponent("id_dsa_pkcs8.pem")

        func runOpenSSL(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            p.arguments = args
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0)
        }

        try runOpenSSL(["dsaparam", "-out", paramPath.path, "1024"])
        try runOpenSSL(["gendsa", "-out", dsaPemPath.path, paramPath.path])
        try runOpenSSL(["pkcs8", "-topk8", "-nocrypt", "-in", dsaPemPath.path, "-out", dsaPkcs8Path.path])

        let msg = Data("SFTPKit-Legacy-DSA-ExchangeHash-Challenge".utf8)
        let dsaPemText = try String(contentsOf: dsaPemPath, encoding: .utf8)
        let dsaPkcs8Text = try String(contentsOf: dsaPkcs8Path, encoding: .utf8)

        let keyA = try SSHPrivateKey.parse(dsaPemText)
        let keyB = try SSHPrivateKey.parse(dsaPkcs8Text)
        #expect(keyA.kind == .dsa)
        #expect(keyB.kind == .dsa)
        #expect(keyA.publicKeyWireBlob == keyB.publicKeyWireBlob)

        let sigBlob = try keyA.sign(payload: msg, algorithm: "ssh-dss")
        let hostPub = try SSHHostPublicKey(rawWireBytes: keyA.publicKeyWireBlob)
        #expect(hostPub.algorithm == "ssh-dss")
        #expect(try hostPub.verify(signatureBlob: sigBlob, over: msg))
        #expect(!(try hostPub.verify(signatureBlob: sigBlob, over: msg + Data([1]))))
    }

    @Test("Real ssh-keygen Ed25519, RSA (OpenSSH & PEM PKCS#1), ECDSA P-256, and passphrase-encrypted keys parse & sign")
    func realSSHKeygenParsingAndSigning() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sftpkit-keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        func runKeygen(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            p.arguments = args
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0)
        }

        let msg = Data("SFTPKit-UserAuth-Challenge-Payload".utf8)

        // 1. Unencrypted Ed25519
        let edPath = tmp.appendingPathComponent("id_ed25519")
        try runKeygen(["-q", "-t", "ed25519", "-N", "", "-f", edPath.path])
        let edKey = try SSHPrivateKey.parse(try String(contentsOf: edPath, encoding: .utf8))
        #expect(edKey.kind == .ed25519)
        let edSig = try edKey.sign(payload: msg, algorithm: "ssh-ed25519")
        let edHost = try SSHHostPublicKey(rawWireBytes: edKey.publicKeyWireBlob)
        #expect(try edHost.verify(signatureBlob: edSig, over: msg))

        // 2. Passphrase-protected Ed25519 (exercises pure-Swift bcrypt_pbkdf + aes256-ctr!)
        let encPath = tmp.appendingPathComponent("id_ed25519_enc")
        try runKeygen(["-q", "-t", "ed25519", "-a", "4", "-N", "PrimuseSFTP!2026", "-f", encPath.path])
        let encText = try String(contentsOf: encPath, encoding: .utf8)
        #expect(throws: SFTPError.invalidPassphrase) {
            _ = try SSHPrivateKey.parse(encText, passphrase: "wrong")
        }
        let decKey = try SSHPrivateKey.parse(encText, passphrase: "PrimuseSFTP!2026")
        #expect(decKey.kind == .ed25519)
        let decSig = try decKey.sign(payload: msg, algorithm: "ssh-ed25519")
        #expect(try SSHHostPublicKey(rawWireBytes: decKey.publicKeyWireBlob).verify(signatureBlob: decSig, over: msg))

        // 3. RSA 2048 in OpenSSH format (exercises pure-Swift BigNat CRT d mod (p-1) -> SecKey rsa-sha2-512 & rsa-sha2-256!)
        let rsaPath = tmp.appendingPathComponent("id_rsa_openssh")
        try runKeygen(["-q", "-t", "rsa", "-b", "2048", "-N", "", "-f", rsaPath.path])
        let rsaKey = try SSHPrivateKey.parse(try String(contentsOf: rsaPath, encoding: .utf8))
        #expect(rsaKey.kind == .rsa)
        for alg in ["rsa-sha2-512", "rsa-sha2-256"] {
            let sig = try rsaKey.sign(payload: msg, algorithm: alg)
            let pub = try SSHHostPublicKey(rawWireBytes: rsaKey.publicKeyWireBlob)
            #expect(try pub.verify(signatureBlob: sig, over: msg))
        }

        // 4. RSA 2048 in PEM PKCS#1 format (-----BEGIN RSA PRIVATE KEY-----)
        let pemPath = tmp.appendingPathComponent("id_rsa_pem")
        try runKeygen(["-q", "-t", "rsa", "-b", "2048", "-m", "PEM", "-N", "", "-f", pemPath.path])
        let pemText = try String(contentsOf: pemPath, encoding: .utf8)
        #expect(pemText.contains("BEGIN RSA PRIVATE KEY"))
        let pemKey = try SSHPrivateKey.parse(pemText)
        #expect(pemKey.kind == .rsa)
        let pemSig = try pemKey.sign(payload: msg, algorithm: "rsa-sha2-256")
        #expect(try SSHHostPublicKey(rawWireBytes: pemKey.publicKeyWireBlob).verify(signatureBlob: pemSig, over: msg))

        // 5. ECDSA P-256 in OpenSSH format
        let ecPath = tmp.appendingPathComponent("id_ecdsa256")
        try runKeygen(["-q", "-t", "ecdsa", "-b", "256", "-N", "", "-f", ecPath.path])
        let ecKey = try SSHPrivateKey.parse(try String(contentsOf: ecPath, encoding: .utf8))
        #expect(ecKey.kind == .ecdsaP256)
        let ecSig = try ecKey.sign(payload: msg, algorithm: "ecdsa-sha2-nistp256")
        #expect(try SSHHostPublicKey(rawWireBytes: ecKey.publicKeyWireBlob).verify(signatureBlob: ecSig, over: msg))
    }

    @Test("Live NAS 192.168.0.2 OpenSSH & Dropbear SFTP matrix when configured")
    func liveNASMatrixWhenConfigured() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["SFTPKIT_LIVE_HOST"], !host.isEmpty,
              let user = env["SFTPKIT_LIVE_USER"],
              let pass = env["SFTPKIT_LIVE_PASS"] else {
            return
        }
        let port = env["SFTPKIT_LIVE_PORT"].flatMap(Int.init) ?? 22
        let workDir = env["SFTPKIT_LIVE_WORKDIR"] ?? "/tmp/sftpkit-qa-live"

        // 1. Wrong password maps cleanly to SFTPError.authenticationFailed
        let badClient = SFTPClient(configuration: .init(
            host: host,
            port: port,
            authentication: .password(username: user, password: pass + "-wrong")
        ))
        await #expect(throws: SFTPError.authenticationFailed) {
            try await badClient.connect()
        }

        // 2. Host key TOFU pin + mismatch detection
        let pinBox = HostKeyBox()
        let gcmClient = SFTPClient(configuration: .init(
            host: host,
            port: port,
            authentication: .password(username: user, password: pass),
            hostKeyValidator: { hk in
                pinBox.store(hk.sha256FingerprintHex)
            },
            cipherPreference: .automatic
        ))
        try await gcmClient.connect()
        #expect(!pinBox.load().isEmpty)
        #expect(await gcmClient.supportsPOSIXRename)
        let modernNeg = await gcmClient.negotiatedAlgorithms
        #expect(modernNeg?.usedLegacyFallback == false)
        #expect(modernNeg?.kex == "curve25519-sha256")
        #expect(modernNeg?.cipherClientToServer == "aes128-gcm@openssh.com")

        try await verifyFullSFTPOperations(client: gcmClient, baseDir: workDir, tag: "gcm")
        await gcmClient.close()

        // Mismatched pin must block before auth
        let mismatchClient = SFTPClient(configuration: .init(
            host: host,
            port: port,
            authentication: .password(username: user, password: pass),
            hostKeyValidator: { hk in
                throw SFTPError.hostKeyMismatch(host: host, port: port, expected: "0000", actual: hk.sha256FingerprintHex)
            }
        ))
        do {
            try await mismatchClient.connect()
            Issue.record("Expected hostKeyMismatch")
        } catch let err as SFTPError {
            if case .hostKeyMismatch = err {} else {
                Issue.record("Unexpected SFTPError \(err)")
            }
        }

        // 3. Forced AES-128-CTR transport cipher mode (.preferAESCTR)
        let ctrClient = SFTPClient(configuration: .init(
            host: host,
            port: port,
            authentication: .password(username: user, password: pass),
            cipherPreference: .preferAESCTR
        ))
        try await ctrClient.connect()
        try await verifyFullSFTPOperations(client: ctrClient, baseDir: workDir, tag: "ctr")
        await ctrClient.close()

        // 4. Public-key auth matrix (Ed25519, RSA rsa-sha2-512, PEM RSA, passphrase-encrypted key) if key directory provided
        if let keyDir = env["SFTPKIT_LIVE_KEYDIR"], !keyDir.isEmpty {
            let keyUser = env["SFTPKIT_LIVE_KEY_USER"] ?? user
            let keyPort = env["SFTPKIT_LIVE_KEY_PORT"].flatMap(Int.init) ?? port
            for (file, passPhrase) in [
                ("id_ed25519", nil as String?),
                ("id_rsa_openssh", nil),
                ("id_rsa_pem", nil),
                ("id_ecdsa256", nil),
                ("id_ed25519_enc", "PrimuseSFTP!2026"),
            ] {
                let text = try String(contentsOfFile: "\(keyDir)/\(file)", encoding: .utf8)
                let priv = try SSHPrivateKey.parse(text, passphrase: passPhrase)
                let kc = SFTPClient(configuration: .init(
                    host: host,
                    port: keyPort,
                    authentication: .privateKey(username: keyUser, key: priv)
                ))
                try await kc.connect()
                let rp = try await kc.realPath(".")
                #expect(!rp.isEmpty)
                await kc.close()
            }
        }

        // 5. Optional secondary SFTP endpoint (e.g. Dropbear AES-CTR or Alpine OpenSSH container)
        if let altPort = env["SFTPKIT_LIVE_ALT_PORT"].flatMap(Int.init),
           let altUser = env["SFTPKIT_LIVE_ALT_USER"],
           let altPass = env["SFTPKIT_LIVE_ALT_PASS"] {
            let altDir = env["SFTPKIT_LIVE_ALT_WORKDIR"] ?? "/tmp/sftpkit-alt"
            let alt = SFTPClient(configuration: .init(
                host: host,
                port: altPort,
                authentication: .password(username: altUser, password: altPass)
            ))
            try await alt.connect()
            try await verifyFullSFTPOperations(client: alt, baseDir: altDir, tag: "alt")
            await alt.close()
        }

        // 6. Extreme Heterogeneous Legacy SSH Endpoints Matrix (Group 1 + 3DES-CBC + ssh-dss, Group 14-SHA1 + AES-128-CBC + ssh-rsa, DH-GEX-SHA256 + AES-192-CTR, and Modern Group 16-SHA512)
        if let legacyUser = env["SFTPKIT_LIVE_LEGACY_USER"],
           let legacyPass = env["SFTPKIT_LIVE_LEGACY_PASS"] {
            let legacyDir = env["SFTPKIT_LIVE_LEGACY_WORKDIR"] ?? "/upload/legacy-qa"

            // 6a. Ancient router simulation: diffie-hellman-group1-sha1 + 3des-cbc + hmac-sha1 + ssh-dss (or ssh-rsa)
            if let g1Port = env["SFTPKIT_LIVE_LEGACY_G1_PORT"].flatMap(Int.init) {
                // Strict modern policy MUST reject legacy-only server
                let strictClient = SFTPClient(configuration: .init(
                    host: host,
                    port: g1Port,
                    authentication: .password(username: legacyUser, password: legacyPass),
                    legacyAlgorithmPolicy: .strictModernOnly
                ))
                do {
                    try await strictClient.connect()
                    Issue.record("Expected strictModernOnly to reject group1-sha1 + 3des-cbc server")
                } catch {
                    // Expected rejection
                }

                // Default .modernWithLegacyFallback MUST automatically retry once and succeed!
                let g1Client = SFTPClient(configuration: .init(
                    host: host,
                    port: g1Port,
                    authentication: .password(username: legacyUser, password: legacyPass)
                ))
                try await g1Client.connect()
                let g1Neg = await g1Client.negotiatedAlgorithms
                #expect(g1Neg?.usedLegacyFallback == true)
                #expect(g1Neg?.kex == "diffie-hellman-group1-sha1")
                #expect(g1Neg?.cipherClientToServer == "3des-cbc")
                #expect(g1Neg?.macClientToServer == "hmac-sha1")
                try await verifyFullSFTPOperations(client: g1Client, baseDir: legacyDir, tag: "legacy-g1-3des")
                await g1Client.close()

                // Optional ssh-dss user private key authentication against the legacy server
                if let dsaKeyPath = env["SFTPKIT_LIVE_LEGACY_DSA_KEY"], !dsaKeyPath.isEmpty {
                    let dsaText = try String(contentsOfFile: dsaKeyPath, encoding: .utf8)
                    let dsaKey = try SSHPrivateKey.parse(dsaText)
                    #expect(dsaKey.kind == .dsa)
                    let dsaClient = SFTPClient(configuration: .init(
                        host: host,
                        port: g1Port,
                        authentication: .privateKey(username: legacyUser, key: dsaKey)
                    ))
                    try await dsaClient.connect()
                    let rp = try await dsaClient.realPath(".")
                    #expect(!rp.isEmpty)
                    await dsaClient.close()
                }
            }

            // 6b. Old NAS firmware simulation: diffie-hellman-group14-sha1 + aes128-cbc + hmac-sha1-etm@openssh.com + ssh-rsa
            if let g14Port = env["SFTPKIT_LIVE_LEGACY_G14_PORT"].flatMap(Int.init) {
                let g14Client = SFTPClient(configuration: .init(
                    host: host,
                    port: g14Port,
                    authentication: .password(username: legacyUser, password: legacyPass)
                ))
                try await g14Client.connect()
                let g14Neg = await g14Client.negotiatedAlgorithms
                #expect(g14Neg?.usedLegacyFallback == true)
                #expect(g14Neg?.kex == "diffie-hellman-group14-sha1")
                #expect(g14Neg?.cipherClientToServer == "aes128-cbc")
                #expect(g14Neg?.hostKey == "ssh-rsa")
                try await verifyFullSFTPOperations(client: g14Client, baseDir: legacyDir, tag: "legacy-g14-cbc")
                await g14Client.close()
            }

            // 6c. Custom moduli DH Group Exchange: diffie-hellman-group-exchange-sha256 + aes192-ctr + hmac-sha2-256
            if let gexPort = env["SFTPKIT_LIVE_LEGACY_GEX_PORT"].flatMap(Int.init) {
                let gexClient = SFTPClient(configuration: .init(
                    host: host,
                    port: gexPort,
                    authentication: .password(username: legacyUser, password: legacyPass)
                ))
                try await gexClient.connect()
                let gexNeg = await gexClient.negotiatedAlgorithms
                #expect(gexNeg?.usedLegacyFallback == true)
                #expect(gexNeg?.kex == "diffie-hellman-group-exchange-sha256")
                #expect(gexNeg?.cipherClientToServer == "aes192-ctr")
                try await verifyFullSFTPOperations(client: gexClient, baseDir: legacyDir, tag: "legacy-dh-gex")
                await gexClient.close()
            }

            // 6d. RFC 8268 Modern Finite-Field DH: diffie-hellman-group16-sha512 + ecdh-sha2-nistp384 (succeeds on Attempt 1!)
            if let modDHPort = env["SFTPKIT_LIVE_MODDH_PORT"].flatMap(Int.init) {
                let modDHClient = SFTPClient(configuration: .init(
                    host: host,
                    port: modDHPort,
                    authentication: .password(username: legacyUser, password: legacyPass),
                    legacyAlgorithmPolicy: .strictModernOnly
                ))
                try await modDHClient.connect()
                let modNeg = await modDHClient.negotiatedAlgorithms
                #expect(modNeg?.usedLegacyFallback == false)
                #expect(modNeg?.kex == "diffie-hellman-group16-sha512")
                try await verifyFullSFTPOperations(client: modDHClient, baseDir: legacyDir, tag: "modern-g16")
                await modDHClient.close()
            }
        }
    }

    private func verifyFullSFTPOperations(client: SFTPClient, baseDir: String, tag: String) async throws {
        let runRoot = "\(baseDir)/run-\(tag)-\(UUID().uuidString.prefix(8))"
        _ = try? await client.createDirectory(baseDir)
        try await client.createDirectory(runRoot)

        // Empty directory returns [] cleanly on first query
        let emptyDir = "\(runRoot)/空目录_Empty"
        try await client.createDirectory(emptyDir)
        let emptyItems = try await client.listDirectory(emptyDir)
        #expect(emptyItems.isEmpty)

        // Missing file throws SFTPStatusError(.noSuchFile) bridging to ENOENT
        do {
            _ = try await client.stat("\(runRoot)/missing-\(UUID().uuidString)")
            Issue.record("Expected ENOENT")
        } catch let err as SFTPStatusError {
            #expect(err.code == .noSuchFile)
            #expect((err as NSError).code == Int(ENOENT))
        }

        // 1.5 MiB pipelined upload -> stat -> SHA-256 pipelined read -> 16-way concurrent range reads -> download
        var rawBytes = [UInt8](repeating: 0, count: 1_572_864)
        for i in 0..<rawBytes.count {
            let v = (i &* 29) &+ ((i >> 7) &* 11) &+ 3
            rawBytes[i] = UInt8(truncatingIfNeeded: v)
        }
        let payload = Data(rawBytes)
        let expectedSHA = SHA256.hash(data: payload)

        let localIn = FileManager.default.temporaryDirectory.appendingPathComponent("sftp-in-\(UUID().uuidString)")
        let localOut = FileManager.default.temporaryDirectory.appendingPathComponent("sftp-out-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: localIn)
            try? FileManager.default.removeItem(at: localOut)
        }
        try payload.write(to: localIn)

        let remoteBin = "\(runRoot)/01 - 某首歌 (Café) - \(tag).flac"
        try await client.upload(from: localIn, to: remoteBin)

        let attrs = try await client.stat(remoteBin)
        #expect(attrs.size == 1_572_864)
        #expect(attrs.isRegularFile)

        let readAll = try await client.read(remoteBin, offset: 0, length: 1_572_864)
        #expect(SHA256.hash(data: readAll) == expectedSHA)

        // 16-way concurrent random-offset range reads over single SSH channel under TSan
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for i in 0..<16 {
                let off = (i * 89_117) % (1_572_864 - 12_288)
                group.addTask {
                    let slice = try await client.read(remoteBin, offset: UInt64(off), length: 12_288)
                    return (off, slice)
                }
            }
            var count = 0
            for try await (off, slice) in group {
                #expect(slice == payload.subdata(in: off..<(off + 12_288)))
                count += 1
            }
            #expect(count == 16)
        }

        // Atomic overwrite rename (posix-rename@openssh.com or safe backup-swap)
        let renamedBin = "\(runRoot)/02 - 已覆盖重命名 - \(tag).flac"
        try await client.writeData(Data("old-placeholder".utf8), to: renamedBin)
        try await client.rename(from: remoteBin, to: renamedBin, overwrite: true)

        try await client.download(renamedBin, to: localOut)
        #expect(SHA256.hash(data: try Data(contentsOf: localOut)) == expectedSHA)

        // Cleanup
        try await client.removeFile(renamedBin)
        try await client.removeDirectory(emptyDir)
        try await client.removeDirectory(runRoot)
    }
}

private final class HostKeyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""
    func store(_ v: String) { lock.withLock { value = v } }
    func load() -> String { lock.withLock { value } }
}
