import Foundation

/// Pure-Swift NTLMv2 + SPNEGO (ASN.1 DER) authenticator ([MS-NLMP] & [MS-SPNG]).
public struct NTLMAuthenticator: Sendable {
    private static let ntlmSignature = Data("NTLMSSP\0".utf8)
    // OID 1.3.6.1.5.5.2 (SPNEGO)
    private static let spnegoOID: [UInt8] = [0x06, 0x06, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x02]
    // OID 1.3.6.1.4.1.311.2.2.10 (NTLMSSP)
    private static let ntlmsspOID: [UInt8] = [0x06, 0x0A, 0x2B, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x02, 0x02, 0x0A]

    // NTLMSSP Negotiate Flags
    private static let flagUnicode: UInt32        = 0x0000_0001
    private static let flagRequestTarget: UInt32  = 0x0000_0004
    private static let flagSign: UInt32           = 0x0000_0010
    private static let flagNTLM: UInt32           = 0x0000_0200
    private static let flagAnonymous: UInt32      = 0x0000_0800
    private static let flagAlwaysSign: UInt32     = 0x0000_8000
    private static let flagExtendedSec: UInt32    = 0x0008_0000
    private static let flagTargetInfo: UInt32     = 0x0080_0000
    private static let flagVersion: UInt32        = 0x0200_0000
    private static let flag128: UInt32            = 0x2000_0000
    private static let flagKeyExch: UInt32        = 0x4000_0000
    private static let flag56: UInt32             = 0x8000_0000

    // Note: Do NOT set NTLMSSP_NEGOTIATE_SIGN (0x0010) or ALWAYS_SIGN (0x8000) inside SPNEGO
    // unless sending an RFC 4178 SPNEGO mechListMIC; SMB2/3 signs at the SMB2 header layer instead.
    private static let defaultFlags: UInt32 =
        flagUnicode | flagRequestTarget | flagNTLM
        | flagExtendedSec | flagTargetInfo | flagVersion | flag128 | flagKeyExch | flag56

    private static let versionBytes: [UInt8] = [0x0A, 0x00, 0x63, 0x45, 0x00, 0x00, 0x00, 0x0F]

    public struct AuthenticateResult: Sendable {
        public let spnegoToken: Data
        public let exportedSessionKey: Data
    }

    // MARK: - Type 1 Negotiate Message wrapped in SPNEGO NegTokenInit

    public static func makeNegotiateToken() -> (ntlmType1: Data, spnegoToken: Data) {
        var w = BinaryWriter(capacity: 40)
        w.writeBytes(ntlmSignature)
        w.writeUInt32LE(1) // NtLmNegotiate
        w.writeUInt32LE(defaultFlags)
        // DomainNameFields (0, 0, 40)
        w.writeUInt16LE(0); w.writeUInt16LE(0); w.writeUInt32LE(40)
        // WorkstationFields (0, 0, 40)
        w.writeUInt16LE(0); w.writeUInt16LE(0); w.writeUInt32LE(40)
        w.writeBytes(versionBytes)
        let type1 = w.data
        return (type1, wrapSPNEGONegTokenInit(ntlmToken: type1))
    }

    // MARK: - Type 2 Challenge Parser & Type 3 Authenticate Builder

    public static func makeAuthenticateToken(
        challengeSecurityBuffer: Data,
        type1Message: Data,
        credential: SMBCredential,
        serverHost: String = ""
    ) throws -> AuthenticateResult {
        let type2 = try extractNTLMSSPMessage(from: challengeSecurityBuffer, expectedType: 2)
        var r = BinaryReader(type2)
        _ = try r.readBytes(8) // NTLMSSP\0
        let msgType = try r.readUInt32LE()
        guard msgType == 2 else {
            throw SMBError.protocolViolation("Expected NTLMSSP Type 2 challenge, got \(msgType)")
        }
        _ = try r.readUInt16LE() // TargetNameLen
        _ = try r.readUInt16LE() // TargetNameMaxLen
        _ = try r.readUInt32LE() // TargetNameOffset
        let serverFlags = try r.readUInt32LE()
        let serverChallenge = try r.readBytes(8)
        _ = try r.readBytes(8) // Reserved

        var targetInfo = Data()
        if (serverFlags & flagTargetInfo) != 0 && r.remainingCount >= 8 {
            let tiLen = Int(try r.readUInt16LE())
            _ = try r.readUInt16LE()
            let tiOff = Int(try r.readUInt32LE())
            if tiLen > 0 && tiOff + tiLen <= type2.count {
                targetInfo = try r.slice(at: tiOff, length: tiLen)
            }
        }

        let negotiatedFlags = defaultFlags & serverFlags
        if credential.isGuest && credential.username.isEmpty && credential.password.isEmpty {
            return anonymousAuthenticate(flags: negotiatedFlags)
        }
        let effectiveUsername = credential.username

        // Compute NTLMv2 ResponseKeyNT = HMAC_MD5(MD4(UTF16LE(password)), UTF16LE(UPPER(user) + domain))
        let pwUTF16 = credential.password.data(using: .utf16LittleEndian) ?? Data()
        let ntHash = SMBCrypto.md4(pwUTF16)
        let identity = (effectiveUsername.uppercased() + credential.domain)
            .data(using: .utf16LittleEndian) ?? Data()
        let responseKeyNT = SMBCrypto.hmacMD5(key: ntHash, message: identity)

        // Inspect AV_PAIRs in targetInfo for MsvAvTimestamp (0x0007), add MsvAvFlags=0x02 (MIC present),
        // and inject MsvAvTargetName ("cifs/<host>") + MsvAvChannelBindings for Windows 11 24H2 / Server EPA hardening.
        let (patchedTargetInfo, timestampTicks) = patchTargetInfoForMICAndEPA(targetInfo, serverHost: serverHost)

        let clientChallenge = SMBCrypto.randomBytes(8)
        // temp = RespType(1)=1, HiRespType(1)=1, Z(6), Time(8), ClientChallenge(8), Z(4), AvPairs, Z(4)
        var temp = BinaryWriter(capacity: 32 + patchedTargetInfo.count)
        temp.writeUInt8(0x01)
        temp.writeUInt8(0x01)
        temp.writeZeros(6)
        temp.writeUInt64LE(timestampTicks)
        temp.writeBytes(clientChallenge)
        temp.writeZeros(4)
        temp.writeBytes(patchedTargetInfo)
        temp.writeZeros(4)

        var challengeAndTemp = Data(capacity: 8 + temp.count)
        challengeAndTemp.append(serverChallenge)
        challengeAndTemp.append(temp.data)
        let ntProofStr = SMBCrypto.hmacMD5(key: responseKeyNT, message: challengeAndTemp)

        var ntChallengeResponse = Data(capacity: 16 + temp.count)
        ntChallengeResponse.append(ntProofStr)
        ntChallengeResponse.append(temp.data)

        // Per [MS-NLMP] 3.3.2: When MsvAvTimestamp is present in TargetInfo, LmChallengeResponse MUST be Z(24)
        let lmChallengeResponse = Data(count: 24)

        let sessionBaseKey = SMBCrypto.hmacMD5(key: responseKeyNT, message: ntProofStr)
        let exportedSessionKey: Data
        let encryptedRandomSessionKey: Data
        if (negotiatedFlags & flagKeyExch) != 0 {
            let randomKey = SMBCrypto.randomBytes(16)
            exportedSessionKey = randomKey
            encryptedRandomSessionKey = SMBCrypto.rc4(key: sessionBaseKey, data: randomKey)
        } else {
            exportedSessionKey = sessionBaseKey
            encryptedRandomSessionKey = Data()
        }

        let domainBytes = credential.domain.data(using: .utf16LittleEndian) ?? Data()
        let userBytes = effectiveUsername.data(using: .utf16LittleEndian) ?? Data()
        let workstationBytes = credential.workstation.data(using: .utf16LittleEndian) ?? Data()

        // Header size = 8(sig) + 4(type=3) + 6*8(secbufs) + 4(flags) + 8(version) + 16(MIC) = 88 bytes
        let fixedHeaderSize = 88
        var payload = BinaryWriter(capacity: domainBytes.count + userBytes.count + workstationBytes.count + ntChallengeResponse.count + 64)

        func addField(_ bytes: Data) -> (len: UInt16, off: UInt32) {
            let off = UInt32(fixedHeaderSize + payload.count)
            payload.writeBytes(bytes)
            return (UInt16(bytes.count), off)
        }

        let domF = addField(domainBytes)
        let usrF = addField(userBytes)
        let wksF = addField(workstationBytes)
        let lmF  = addField(lmChallengeResponse)
        let ntF  = addField(ntChallengeResponse)
        let skF  = addField(encryptedRandomSessionKey)

        var hdr = BinaryWriter(capacity: fixedHeaderSize + payload.count)
        hdr.writeBytes(ntlmSignature)
        hdr.writeUInt32LE(3) // NtLmAuthenticate
        for f in [lmF, ntF, domF, usrF, wksF, skF] {
            hdr.writeUInt16LE(f.len)
            hdr.writeUInt16LE(f.len)
            hdr.writeUInt32LE(f.off)
        }
        hdr.writeUInt32LE(negotiatedFlags)
        hdr.writeBytes(versionBytes)
        let micOffset = hdr.count // offset 72
        hdr.writeZeros(16)        // MIC placeholder
        hdr.writeBytes(payload.data)

        var type3 = hdr.data
        // Compute MIC = HMAC_MD5(ExportedSessionKey, Type1 || Type2 || Type3_with_zero_MIC)
        var transcript = Data(capacity: type1Message.count + type2.count + type3.count)
        transcript.append(type1Message)
        transcript.append(type2)
        transcript.append(type3)
        let mic = SMBCrypto.hmacMD5(key: exportedSessionKey, message: transcript)
        type3.replaceSubrange(micOffset..<(micOffset + 16), with: mic)

        return AuthenticateResult(
            spnegoToken: wrapSPNEGONegTokenResp(ntlmToken: type3),
            exportedSessionKey: exportedSessionKey
        )
    }

    /// [MS-NLMP] 3.3.2 distinguishes empty credentials from a user named "guest".
    private static func anonymousAuthenticate(flags: UInt32) -> AuthenticateResult {
        let anonymousFlags = (flags & ~(flagKeyExch | flagSign | flagAlwaysSign | flagTargetInfo)) | flagAnonymous
        let hasVersion = anonymousFlags & flagVersion != 0
        let length = hasVersion ? 72 : 64
        var message = BinaryWriter(capacity: length + 1)
        message.writeBytes(ntlmSignature)
        message.writeUInt32LE(3)
        message.writeUInt16LE(1)
        message.writeUInt16LE(1)
        message.writeUInt32LE(UInt32(length))
        message.writeZeros(5 * 8) // No NT response, domain, account, workstation or session key.
        message.writeUInt32LE(anonymousFlags)
        if hasVersion { message.writeBytes(versionBytes) }
        message.writeUInt8(0)
        return AuthenticateResult(spnegoToken: wrapSPNEGONegTokenResp(ntlmToken: message.data),
                                  exportedSessionKey: Data())
    }

    private static func patchTargetInfoForMICAndEPA(_ targetInfo: Data, serverHost: String) -> (Data, UInt64) {
        let cleanHost = sanitizeTargetHost(serverHost)
        var r = BinaryReader(targetInfo)
        var out = BinaryWriter(capacity: targetInfo.count + 96)
        var serverTimestamp: UInt64?
        var sawFlags = false
        var sawTargetName = false
        var sawChannelBindings = false

        while r.remainingCount >= 4 {
            guard let avID = try? r.readUInt16LE(),
                  let avLen = try? r.readUInt16LE(),
                  r.remainingCount >= Int(avLen),
                  let val = try? r.readBytes(Int(avLen)) else {
                break
            }
            if avID == 0x0000 { // MsvAvEOL
                break
            }
            if avID == 0x0007 && avLen == 8 { // MsvAvTimestamp
                var vr = BinaryReader(val)
                serverTimestamp = try? vr.readUInt64LE()
            }
            if avID == 0x0009 {
                sawTargetName = true
            }
            if avID == 0x000A {
                sawChannelBindings = true
            }
            if avID == 0x0006 && avLen == 4 { // MsvAvFlags
                sawFlags = true
                var vr = BinaryReader(val)
                let existing = (try? vr.readUInt32LE()) ?? 0
                out.writeUInt16LE(0x0006)
                out.writeUInt16LE(4)
                out.writeUInt32LE(existing | 0x0000_0002)
            } else {
                out.writeUInt16LE(avID)
                out.writeUInt16LE(avLen)
                out.writeBytes(val)
            }
        }
        if !sawFlags {
            out.writeUInt16LE(0x0006) // MsvAvFlags
            out.writeUInt16LE(4)
            out.writeUInt32LE(0x0000_0002) // MIC provided
        }
        // Windows 11 24H2 / Windows Server EPA (`SmbServerNameHardeningLevel`):
        // Provide MsvAvTargetName ("cifs/<host>") and 16-byte zero MsvAvChannelBindings.
        if !sawTargetName && !cleanHost.isEmpty,
           let spnUTF16 = "cifs/\(cleanHost)".data(using: .utf16LittleEndian) {
            out.writeUInt16LE(0x0009) // MsvAvTargetName
            out.writeUInt16LE(UInt16(spnUTF16.count))
            out.writeBytes(spnUTF16)
        }
        if !sawChannelBindings {
            out.writeUInt16LE(0x000A) // MsvAvChannelBindings
            out.writeUInt16LE(16)
            out.writeZeros(16)
        }
        out.writeUInt16LE(0x0000) // MsvAvEOL
        out.writeUInt16LE(0)

        let ts = serverTimestamp ?? WindowsFileTime.fromDate(Date())
        return (out.data, ts)
    }

    internal static func sanitizeTargetHost(_ rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return "" }
        if host.hasPrefix("["), let closeIdx = host.firstIndex(of: "]") {
            host = String(host[host.index(after: host.startIndex)..<closeIdx])
        } else {
            let colonCount = host.filter { $0 == ":" }.count
            if colonCount == 1, let colonIdx = host.lastIndex(of: ":") {
                host = String(host[..<colonIdx])
            }
        }
        if let pctIdx = host.firstIndex(of: "%") {
            host = String(host[..<pctIdx])
        }
        return host
    }

    // MARK: - Minimal ASN.1 DER Helpers for SPNEGO ([MS-SPNG])

    private static func derTLV(tag: UInt8, content: Data) -> Data {
        var out = Data()
        out.append(tag)
        let n = content.count
        if n < 0x80 {
            out.append(UInt8(n))
        } else if n <= 0xFF {
            out.append(0x81)
            out.append(UInt8(n))
        } else if n <= 0xFFFF {
            out.append(0x82)
            out.append(UInt8((n >> 8) & 0xFF))
            out.append(UInt8(n & 0xFF))
        } else {
            out.append(0x83)
            out.append(UInt8((n >> 16) & 0xFF))
            out.append(UInt8((n >> 8) & 0xFF))
            out.append(UInt8(n & 0xFF))
        }
        out.append(content)
        return out
    }

    private static func wrapSPNEGONegTokenInit(ntlmToken: Data) -> Data {
        let mechTypes = derTLV(tag: 0xA0, content: derTLV(tag: 0x30, content: Data(ntlmsspOID)))
        let mechToken = derTLV(tag: 0xA2, content: derTLV(tag: 0x04, content: ntlmToken))
        var seqBody = Data()
        seqBody.append(mechTypes)
        seqBody.append(mechToken)
        let negTokenInit = derTLV(tag: 0xA0, content: derTLV(tag: 0x30, content: seqBody))
        var appBody = Data(spnegoOID)
        appBody.append(negTokenInit)
        return derTLV(tag: 0x60, content: appBody)
    }

    private static func wrapSPNEGONegTokenResp(ntlmToken: Data) -> Data {
        let responseToken = derTLV(tag: 0xA2, content: derTLV(tag: 0x04, content: ntlmToken))
        return derTLV(tag: 0xA1, content: derTLV(tag: 0x30, content: responseToken))
    }

    private static func extractNTLMSSPMessage(from buffer: Data, expectedType: UInt32) throws -> Data {
        // Locate NTLMSSP\0 inside raw or SPNEGO-wrapped token and parse DER OCTET STRING length if wrapped
        guard let sigRange = buffer.range(of: ntlmSignature) else {
            throw SMBError.malformedPacket("NTLMSSP signature missing from server security buffer")
        }
        let start = sigRange.lowerBound
        // Check if preceded by ASN.1 OCTET STRING tag 0x04 + DER length
        let relStart = buffer.distance(from: buffer.startIndex, to: start)
        if relStart >= 2 {
            if buffer[buffer.index(start, offsetBy: -2)] == 0x04 {
                let len = Int(buffer[buffer.index(start, offsetBy: -1)])
                if len < 0x80 && relStart + len <= buffer.count {
                    return Data(buffer[start..<buffer.index(start, offsetBy: len)])
                }
            }
            if relStart >= 3 && buffer[buffer.index(start, offsetBy: -3)] == 0x04 && buffer[buffer.index(start, offsetBy: -2)] == 0x81 {
                let len = Int(buffer[buffer.index(start, offsetBy: -1)])
                if relStart + len <= buffer.count {
                    return Data(buffer[start..<buffer.index(start, offsetBy: len)])
                }
            }
            if relStart >= 4 && buffer[buffer.index(start, offsetBy: -4)] == 0x04 && buffer[buffer.index(start, offsetBy: -3)] == 0x82 {
                let hi = Int(buffer[buffer.index(start, offsetBy: -2)])
                let lo = Int(buffer[buffer.index(start, offsetBy: -1)])
                let len = (hi << 8) | lo
                if relStart + len <= buffer.count {
                    return Data(buffer[start..<buffer.index(start, offsetBy: len)])
                }
            }
        }
        let candidate = Data(buffer[start..<buffer.endIndex])
        var r = BinaryReader(candidate)
        _ = try r.readBytes(8)
        let t = try r.readUInt32LE()
        guard t == expectedType else {
            throw SMBError.malformedPacket("Expected NTLMSSP type \(expectedType), got \(t)")
        }
        return candidate
    }
}
