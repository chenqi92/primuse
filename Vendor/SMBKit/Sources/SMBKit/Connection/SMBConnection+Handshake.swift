import CryptoKit
import Foundation

extension SMBConnection {
    internal struct NegotiateOutcome: Sendable {
        let dialect: SMBDialect
        let serverSecurityMode: UInt16
        let serverGUID: UUID
        let serverCapabilities: UInt32
        let maxTransactSize: UInt32
        let maxReadSize: UInt32
        let maxWriteSize: UInt32
        let signingAlgorithm: SMBSigningAlgorithm
        let cipher: SMBCipher?
    }

    /// Formats a host string for `SMB2_TREE_CONNECT` UNC (`\\<server>\<share>`), stripping brackets, `:port`, and `%zone`.
    public nonisolated static func formatUNCHost(_ rawHost: String) -> String {
        let cleaned = NTLMAuthenticator.sanitizeTargetHost(rawHost)
        return cleaned.isEmpty ? rawHost : cleaned
    }

    /// Returns `true` when `host` is an IPv4 or IPv6 literal rather than a DNS/NetBIOS hostname.
    internal nonisolated static func isIPLiteral(_ rawHost: String) -> Bool {
        let clean = NTLMAuthenticator.sanitizeTargetHost(rawHost)
        guard !clean.isEmpty else { return false }
        if clean.contains(":") {
            return true // IPv6 literal
        }
        var addr4 = in_addr()
        return clean.withCString { inet_pton(AF_INET, $0, &addr4) == 1 }
    }

    internal func updatePreauthHash(with rawPDU: Data) {
        var input = Data(capacity: preauthHash.count + rawPDU.count)
        input.append(preauthHash)
        input.append(rawPDU)
        preauthHash = Data(SHA512.hash(data: input))
    }

    // MARK: - SMB2 NEGOTIATE

    internal func performNegotiate() async throws -> NegotiateOutcome {
        let dialects = configuration.allowedDialects
        guard !dialects.isEmpty else {
            throw SMBError.invalidConfiguration("allowedDialects must not be empty")
        }
        let includes311 = dialects.contains(.v3_1_1)
        let includes3x = dialects.contains { $0 >= .v3_0 }

        var body = BinaryWriter(capacity: 192)
        body.writeUInt16LE(36) // StructureSize
        body.writeUInt16LE(UInt16(dialects.count))
        let secMode: UInt16 = configuration.requireSigning ? 0x0003 : 0x0001
        body.writeUInt16LE(secMode)
        body.writeUInt16LE(0) // Reserved

        // SMB2_GLOBAL_CAP_LARGE_MTU (0x04) | SMB2_GLOBAL_CAP_ENCRYPTION (0x40 for 3.0/3.0.2)
        var caps: UInt32 = dialects.contains(where: { $0 >= .v2_1 }) ? 0x0000_0004 : 0
        if includes3x { caps |= 0x0000_0040 }
        body.writeUInt32LE(caps)
        body.writeUUID(clientGUID)

        let contextMetaPos = body.count
        if includes311 {
            body.writeUInt32LE(0) // NegotiateContextOffset placeholder
            body.writeUInt16LE(3) // NegotiateContextCount = 3
            body.writeUInt16LE(0) // Reserved2
        } else {
            body.writeUInt64LE(0) // ClientStartTime
        }

        for d in dialects {
            body.writeUInt16LE(d.rawValue)
        }

        if includes311 {
            let totalSoFar = 64 + body.count
            let pad = (8 - (totalSoFar % 8)) % 8
            body.writeZeros(pad)
            let contextOffsetFromHeader = UInt32(64 + body.count)
            body.patchUInt32LE(at: contextMetaPos, value: contextOffsetFromHeader)

            // Context 1: SMB2_PREAUTH_INTEGRITY_CAPABILITIES (0x0001)
            let salt = SMBCrypto.randomBytes(32)
            var ctx1 = BinaryWriter(capacity: 38)
            ctx1.writeUInt16LE(1)  // HashAlgorithmCount = 1
            ctx1.writeUInt16LE(32) // SaltLength = 32
            ctx1.writeUInt16LE(0x0001) // SHA-512
            ctx1.writeBytes(salt)
            appendNegotiateContext(type: 0x0001, data: ctx1.data, into: &body, isLast: false)

            // Context 2: SMB2_ENCRYPTION_CAPABILITIES (0x0002)
            var ctx2 = BinaryWriter(capacity: 10)
            ctx2.writeUInt16LE(4)
            ctx2.writeUInt16LE(SMBCipher.aes256GCM.rawValue)
            ctx2.writeUInt16LE(SMBCipher.aes128GCM.rawValue)
            ctx2.writeUInt16LE(SMBCipher.aes256CCM.rawValue)
            ctx2.writeUInt16LE(SMBCipher.aes128CCM.rawValue)
            appendNegotiateContext(type: 0x0002, data: ctx2.data, into: &body, isLast: false)

            // Context 3: SMB2_SIGNING_CAPABILITIES (0x0008)
            var ctx3 = BinaryWriter(capacity: 8)
            ctx3.writeUInt16LE(3)
            ctx3.writeUInt16LE(SMBSigningAlgorithm.aes128GMAC.rawValue)
            ctx3.writeUInt16LE(SMBSigningAlgorithm.aes128CMAC.rawValue)
            ctx3.writeUInt16LE(SMBSigningAlgorithm.hmacSHA256.rawValue)
            appendNegotiateContext(type: 0x0008, data: ctx3.data, into: &body, isLast: true)
        }

        preauthHash = Data(count: 64)
        let responses = try await sendCompound(
            [SMBPendingRequestSpec(command: .negotiate, body: body.data)],
            allowEncrypt: false,
            recordPreauthTranscript: includes311
        )
        guard let resp = responses.first else {
            throw SMBError.protocolViolation("Empty negotiate response")
        }
        guard resp.header.status.isSuccess else {
            throw SMBError.serverStatus(resp.header.status, command: .negotiate)
        }

        var r = BinaryReader(resp.body)
        let structSize = try r.readUInt16LE()
        guard structSize == 65 else {
            throw SMBError.malformedPacket("Expected NEGOTIATE response size 65, got \(structSize)")
        }
        let serverSecMode = try r.readUInt16LE()
        let rawDialect = try r.readUInt16LE()
        guard let dialect = SMBDialect(rawValue: rawDialect), dialects.contains(dialect) else {
            throw SMBError.protocolViolation("Server selected unsupported dialect 0x\(String(rawDialect, radix: 16))")
        }
        let negCtxCount = try r.readUInt16LE()
        let serverGUID = try r.readUUID()
        let serverCaps = try r.readUInt32LE()
        let maxTrans = try r.readUInt32LE()
        let maxRead = try r.readUInt32LE()
        let maxWrite = try r.readUInt32LE()
        _ = try r.readUInt64LE() // SystemTime
        _ = try r.readUInt64LE() // ServerStartTime
        _ = try r.readUInt16LE() // SecurityBufferOffset
        _ = try r.readUInt16LE() // SecurityBufferLength
        let negCtxOffset = Int(try r.readUInt32LE())

        if dialect == .v3_1_1 {
            updatePreauthHash(with: resp.rawPDU)
        }

        multiCreditEnabled = dialect.supportsMultiCredit && ((serverCaps & 0x0000_0004) != 0)

        var chosenSigning: SMBSigningAlgorithm = (dialect >= .v3_0) ? .aes128CMAC : .hmacSHA256
        var chosenCipher: SMBCipher? = (dialect == .v3_0 || dialect == .v3_0_2) && ((serverCaps & 0x40) != 0)
            ? .aes128CCM
            : nil

        if dialect == .v3_1_1 && negCtxCount > 0 && negCtxOffset >= 64 && negCtxOffset < resp.rawPDU.count {
            var cr = BinaryReader(resp.rawPDU, offset: negCtxOffset)
            for idx in 0..<Int(negCtxCount) {
                guard cr.remainingCount >= 8 else { break }
                let ctxType = try cr.readUInt16LE()
                let ctxLen = Int(try cr.readUInt16LE())
                _ = try cr.readUInt32LE()
                guard cr.remainingCount >= ctxLen else { break }
                let ctxData = try cr.readBytes(ctxLen)
                var dr = BinaryReader(ctxData)
                if ctxType == 0x0002 && dr.remainingCount >= 4 {
                    let count = try dr.readUInt16LE()
                    if count >= 1 {
                        let cid = try dr.readUInt16LE()
                        if cid != 0 { chosenCipher = SMBCipher(rawValue: cid) }
                    }
                } else if ctxType == 0x0008 && dr.remainingCount >= 4 {
                    let count = try dr.readUInt16LE()
                    if count >= 1 {
                        let sid = try dr.readUInt16LE()
                        if let alg = SMBSigningAlgorithm(rawValue: sid) {
                            chosenSigning = alg
                        }
                    }
                }
                if idx + 1 < Int(negCtxCount) {
                    let rem = cr.offset % 8
                    if rem != 0 && cr.remainingCount >= (8 - rem) {
                        try cr.skip(8 - rem)
                    }
                }
            }
        }

        return NegotiateOutcome(
            dialect: dialect,
            serverSecurityMode: serverSecMode,
            serverGUID: serverGUID,
            serverCapabilities: serverCaps,
            maxTransactSize: maxTrans,
            maxReadSize: maxRead,
            maxWriteSize: maxWrite,
            signingAlgorithm: chosenSigning,
            cipher: chosenCipher
        )
    }

    private func appendNegotiateContext(type: UInt16, data: Data, into writer: inout BinaryWriter, isLast: Bool) {
        writer.writeUInt16LE(type)
        writer.writeUInt16LE(UInt16(data.count))
        writer.writeUInt32LE(0)
        writer.writeBytes(data)
        if !isLast {
            let total = 64 + writer.count
            let pad = (8 - (total % 8)) % 8
            writer.writeZeros(pad)
        }
    }

    // MARK: - SMB2 SESSION_SETUP (Kerberos GSS / SPNEGO + Pure-Swift NTLMv2 + Guest)

    internal func performSessionSetup(negotiated: NegotiateOutcome) async throws {
        switch configuration.authentication {
        case .kerberosOnly:
            try await performKerberosSessionSetup(negotiated: negotiated, allowPreWireFallback: false)

        case .ntlmv2Only:
            try await performNTLMSessionSetup(negotiated: negotiated)

        case .automatic:
            if shouldAttemptKerberos() {
                let completedViaKerberos = try await performKerberosSessionSetup(
                    negotiated: negotiated,
                    allowPreWireFallback: true
                )
                if completedViaKerberos {
                    return
                }
            }
            try await performNTLMSessionSetup(negotiated: negotiated)
        }
    }

    private func shouldAttemptKerberos() -> Bool {
        guard GSSKerberosAuthenticator.isSupported, !configuration.credential.isGuest else {
            return false
        }
        if let explicitSPNHost = configuration.kerberosServerPrincipalHost, !explicitSPNHost.isEmpty {
            return true
        }
        guard !Self.isIPLiteral(configuration.host) else {
            return false
        }
        let cred = configuration.credential
        if !cred.domain.isEmpty || cred.username.contains("@") || cred.password.isEmpty {
            return true
        }
        if ProcessInfo.processInfo.environment["KRB5_CONFIG"] != nil {
            return true
        }
        return GSSKerberosAuthenticator.hasDefaultKerberosTicket()
    }

    /// Runs Kerberos (`krb5` SPNEGO) `SESSION_SETUP`.
    /// When `allowPreWireFallback` is `true` and KDC/credential acquisition fails before any `SESSION_SETUP`
    /// packet is transmitted on the SMB socket, returns `false` so the caller can fall back to NTLMv2 on the same connection.
    @discardableResult
    private func performKerberosSessionSetup(
        negotiated: NegotiateOutcome,
        allowPreWireFallback: Bool
    ) async throws -> Bool {
        let spnHost = configuration.kerberosServerPrincipalHost ?? configuration.host
        let gss: GSSKerberosAuthenticator
        let initialStep: GSSKerberosAuthenticator.StepOutput
        do {
            gss = try GSSKerberosAuthenticator(serverPrincipalHost: spnHost, credential: configuration.credential)
            initialStep = try gss.step(incomingToken: nil)
            guard !initialStep.token.isEmpty else {
                throw SMBError.authenticationFailed(.logonFailure)
            }
        } catch {
            if allowPreWireFallback {
                return false
            }
            throw error
        }

        markAttemptedWireKerberos()
        let is311 = (negotiated.dialect == .v3_1_1)
        var nextToken = initialStep.token
        var gssComplete = initialStep.isComplete

        for round in 1...6 {
            let reqBody = buildSessionSetupBody(securityBuffer: nextToken)
            let respList = try await sendCompound(
                [SMBPendingRequestSpec(command: .sessionSetup, body: reqBody)],
                allowEncrypt: false,
                recordPreauthTranscript: is311
            )
            guard let resp = respList.first else {
                throw SMBError.protocolViolation("Missing Kerberos SESSION_SETUP Round \(round) response")
            }
            if resp.header.sessionID != 0 {
                setSessionID(resp.header.sessionID)
            }

            let (sessionFlags, serverSecBuf) = try parseSessionSetupResponse(resp.rawPDU)

            if resp.header.status == .moreProcessingRequired {
                if is311 {
                    updatePreauthHash(with: resp.rawPDU)
                }
                let stepOut = try gss.step(incomingToken: serverSecBuf)
                nextToken = stepOut.token
                gssComplete = stepOut.isComplete
                continue
            }

            guard resp.header.status.isSuccess else {
                throw SMBError.authenticationFailed(resp.header.status)
            }

            if !serverSecBuf.isEmpty && !gssComplete {
                let finalStep = try gss.step(incomingToken: serverSecBuf)
                gssComplete = finalStep.isComplete
            }

            let fullSessionKey = try gss.exportSessionKey()
            try finalizeSessionKeys(
                negotiated: negotiated,
                authenticationMechanism: "Kerberos",
                sessionFlags: sessionFlags,
                exportedSessionKey: fullSessionKey,
                forceGuest: false
            )

            if !isGuestSession && (signingRequired || resp.header.flags.contains(.signed)) {
                guard resp.header.flags.contains(.signed), let key = signingKey else {
                    throw SMBError.signatureVerificationFailed
                }
                let ok = try SMBCrypto.verifyPDUSignature(resp.rawPDU, algorithm: signingAlgorithm, signingKey: key)
                guard ok else {
                    throw SMBError.signatureVerificationFailed
                }
            }
            return true
        }

        throw SMBError.protocolViolation("Kerberos SESSION_SETUP exceeded maximum token rounds")
    }

    private func performNTLMSessionSetup(negotiated: NegotiateOutcome) async throws {
        let is311 = (negotiated.dialect == .v3_1_1)
        let (type1, spnegoInit) = NTLMAuthenticator.makeNegotiateToken()

        // Round 1: NTLMSSP_NEGOTIATE
        let body1 = buildSessionSetupBody(securityBuffer: spnegoInit)
        let resp1List = try await sendCompound(
            [SMBPendingRequestSpec(command: .sessionSetup, body: body1)],
            allowEncrypt: false,
            recordPreauthTranscript: is311
        )
        guard let resp1 = resp1List.first else {
            throw SMBError.protocolViolation("Missing SESSION_SETUP Round 1 response")
        }

        if resp1.header.status != .moreProcessingRequired && !resp1.header.status.isSuccess {
            throw SMBError.authenticationFailed(resp1.header.status)
        }

        setSessionID(resp1.header.sessionID)
        if is311 {
            updatePreauthHash(with: resp1.rawPDU)
        }

        let (flags1, secBuf1) = try parseSessionSetupResponse(resp1.rawPDU)

        if resp1.header.status.isSuccess {
            try finalizeSessionKeys(
                negotiated: negotiated,
                authenticationMechanism: "Guest",
                sessionFlags: flags1,
                exportedSessionKey: Data(count: 16),
                forceGuest: true
            )
            return
        }

        // Round 2: NTLMSSP_AUTH (with EPA MsvAvTargetName & MsvAvChannelBindings)
        let authResult = try NTLMAuthenticator.makeAuthenticateToken(
            challengeSecurityBuffer: secBuf1,
            type1Message: type1,
            credential: configuration.credential,
            serverHost: configuration.host
        )
        let body2 = buildSessionSetupBody(securityBuffer: authResult.spnegoToken)

        let resp2List = try await sendCompound(
            [SMBPendingRequestSpec(command: .sessionSetup, body: body2)],
            allowEncrypt: false,
            recordPreauthTranscript: is311
        )
        guard let resp2 = resp2List.first else {
            throw SMBError.protocolViolation("Missing SESSION_SETUP Round 2 response")
        }
        guard resp2.header.status.isSuccess else {
            throw SMBError.authenticationFailed(resp2.header.status)
        }

        let (flags2, _) = try parseSessionSetupResponse(resp2.rawPDU)
        let mechName = configuration.credential.isGuest ? "Guest" : "NTLMv2"
        try finalizeSessionKeys(
            negotiated: negotiated,
            authenticationMechanism: mechName,
            sessionFlags: flags2,
            exportedSessionKey: authResult.exportedSessionKey,
            forceGuest: configuration.credential.isGuest
        )

        if !isGuestSession && (signingRequired || resp2.header.flags.contains(.signed)) {
            guard resp2.header.flags.contains(.signed), let key = signingKey else {
                throw SMBError.signatureVerificationFailed
            }
            let ok = try SMBCrypto.verifyPDUSignature(resp2.rawPDU, algorithm: signingAlgorithm, signingKey: key)
            guard ok else {
                throw SMBError.signatureVerificationFailed
            }
        }
    }

    private func buildSessionSetupBody(securityBuffer: Data) -> Data {
        var w = BinaryWriter(capacity: 24 + securityBuffer.count)
        w.writeUInt16LE(25) // StructureSize
        w.writeUInt8(0)     // Flags
        w.writeUInt8(configuration.requireSigning ? 0x03 : 0x01) // SecurityMode
        w.writeUInt32LE(0)  // Capabilities
        w.writeUInt32LE(0)  // Channel
        w.writeUInt16LE(UInt16(64 + 24)) // SecurityBufferOffset
        w.writeUInt16LE(UInt16(securityBuffer.count))
        w.writeUInt64LE(0)  // PreviousSessionId
        w.writeBytes(securityBuffer)
        return w.data
    }

    private func parseSessionSetupResponse(_ rawPDU: Data) throws -> (sessionFlags: UInt16, securityBuffer: Data) {
        var r = BinaryReader(rawPDU, offset: 64)
        let structSize = try r.readUInt16LE()
        guard structSize == 9 else {
            throw SMBError.malformedPacket("Expected SESSION_SETUP response size 9, got \(structSize)")
        }
        let sessionFlags = try r.readUInt16LE()
        let secOff = Int(try r.readUInt16LE())
        let secLen = Int(try r.readUInt16LE())
        var secBuf = Data()
        if secLen > 0 && secOff >= 64 && secOff + secLen <= rawPDU.count {
            secBuf = Data(rawPDU[(rawPDU.startIndex + secOff)..<(rawPDU.startIndex + secOff + secLen)])
        }
        return (sessionFlags, secBuf)
    }

    /// Derives `SigningKey`, `EncryptionKey`, and `DecryptionKey` per `[MS-SMB2] 3.2.5.3.1` & `3.1.4.2`:
    /// - `SessionKey` is always the first 16 bytes (zero-padded if `< 16` bytes), used for all 128-bit KDFs.
    /// - `FullSessionKey` (up to 32 bytes from Kerberos AES-256) is used as `Ki` when deriving 256-bit
    ///   `AES-256-GCM` / `AES-256-CCM` keys in SMB `3.1.1`.
    private func finalizeSessionKeys(
        negotiated: NegotiateOutcome,
        authenticationMechanism: String,
        sessionFlags: UInt16,
        exportedSessionKey: Data,
        forceGuest: Bool
    ) throws {
        let serverMarkedGuestOrNull = (sessionFlags & 0x0003) != 0
        let isGuest = forceGuest || serverMarkedGuestOrNull
        let serverRequiresSigning = (negotiated.serverSecurityMode & 0x0002) != 0
        let serverRequiresEncryption = (sessionFlags & 0x0004) != 0

        if isGuest {
            if configuration.requireEncryption {
                throw SMBError.encryptionFailed("SMB encryption is required but session was established as guest/anonymous")
            }
            if configuration.requireSigning || (!configuration.credential.isGuest && serverRequiresSigning) {
                throw SMBError.protocolViolation("SMB signing is required but session was downgraded to guest/anonymous")
            }
        }

        self.isGuestSession = isGuest
        self.signingAlgorithm = negotiated.signingAlgorithm
        self.cipher = isGuest ? nil : negotiated.cipher

        self.signingRequired = !isGuest && (configuration.requireSigning || serverRequiresSigning)
        self.sessionEncrypted = !isGuest && (configuration.requireEncryption || serverRequiresEncryption)

        if !isGuest {
            var sessionKey16 = Data(exportedSessionKey.prefix(16))
            if sessionKey16.count < 16 {
                sessionKey16.append(Data(count: 16 - sessionKey16.count))
            }
            let fullSessionKey: Data
            if exportedSessionKey.count >= 32 {
                fullSessionKey = Data(exportedSessionKey.prefix(32))
            } else if exportedSessionKey.count >= 16 {
                fullSessionKey = exportedSessionKey
            } else {
                fullSessionKey = sessionKey16
            }

            switch negotiated.dialect {
            case .v2_0_2, .v2_1:
                self.signingKey = sessionKey16
                self.encryptionKey = nil
                self.decryptionKey = nil

            case .v3_0, .v3_0_2:
                self.signingKey = SMBCrypto.deriveKeySP800_108(
                    ki: sessionKey16,
                    labelASCIIWithNull: "SMB2AESCMAC",
                    context: Data("SmbSign\0".utf8),
                    bitLength: 128
                )
                if negotiated.cipher != nil {
                    self.encryptionKey = SMBCrypto.deriveKeySP800_108(
                        ki: sessionKey16,
                        labelASCIIWithNull: "SMB2AESCCM",
                        context: Data("ServerIn \0".utf8),
                        bitLength: 128
                    )
                    self.decryptionKey = SMBCrypto.deriveKeySP800_108(
                        ki: sessionKey16,
                        labelASCIIWithNull: "SMB2AESCCM",
                        context: Data("ServerOut\0".utf8),
                        bitLength: 128
                    )
                }

            case .v3_1_1:
                self.signingKey = SMBCrypto.deriveKeySP800_108(
                    ki: sessionKey16,
                    labelASCIIWithNull: "SMBSigningKey",
                    context: preauthHash,
                    bitLength: 128
                )
                if let cipher = negotiated.cipher {
                    let bits = cipher.keyByteCount * 8
                    let cipherKi = (cipher.keyByteCount == 32) ? fullSessionKey : sessionKey16
                    self.encryptionKey = SMBCrypto.deriveKeySP800_108(
                        ki: cipherKi,
                        labelASCIIWithNull: "SMBC2SCipherKey",
                        context: preauthHash,
                        bitLength: bits
                    )
                    self.decryptionKey = SMBCrypto.deriveKeySP800_108(
                        ki: cipherKi,
                        labelASCIIWithNull: "SMBS2CCipherKey",
                        context: preauthHash,
                        bitLength: bits
                    )
                }
            }

            if self.sessionEncrypted {
                guard self.cipher != nil, self.encryptionKey != nil, self.decryptionKey != nil else {
                    throw SMBError.encryptionFailed(
                        "SMB encryption is required (dialect \(negotiated.dialect)) but no cipher/keys were negotiated"
                    )
                }
            }
            if self.signingRequired {
                guard self.signingKey != nil else {
                    throw SMBError.protocolViolation("SMB signing is required but no signing key was derived")
                }
            }
        }

        let effectiveMech = isGuest ? "Guest" : authenticationMechanism
        setSessionInfo(
            SMBNegotiatedSessionInfo(
                dialect: negotiated.dialect,
                authenticationMechanism: effectiveMech,
                signingAlgorithm: negotiated.signingAlgorithm,
                cipher: self.cipher,
                isSigningRequired: self.signingRequired,
                isSessionEncrypted: self.sessionEncrypted,
                isGuest: isGuest,
                maxTransactSize: min(negotiated.maxTransactSize, 8_388_608),
                maxReadSize: min(negotiated.maxReadSize, 8_388_608),
                maxWriteSize: min(negotiated.maxWriteSize, 8_388_608),
                serverGUID: negotiated.serverGUID
            )
        )
    }
}

/// Internal structured timeout helper.
func withTimeout<T: Sendable>(_ duration: Duration, operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            try await operation()
        }
        group.addTask {
            try await Task.sleep(for: duration)
            throw SMBError.timeout
        }
        guard let result = try await group.next() else {
            throw SMBError.timeout
        }
        group.cancelAll()
        return result
    }
}
