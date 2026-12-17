import Darwin
import Foundation

/// Pure-Swift 6 Kerberos V5 KDC TCP client (`AS-REQ` / `PA-ENC-TIMESTAMP` -> `AS-REP` -> `TGS-REQ` -> `TGS-REP`)
/// working identically across macOS, iOS, and tvOS without requiring `/etc/krb5.conf` or `GSS.framework`.
enum KerberosKDCClient {
    struct ServiceContextMaterial: Sendable {
        let gssInitialToken: Data
        let serviceSessionKey: KerberosCrypto.SessionKey
        let initiatorSubkey: KerberosCrypto.SessionKey
        let initiatorSequenceNumber: UInt32
    }

    static func acquireNFSInitialToken(
        credentials: NFSKerberosCredentials,
        nfsServerHost: String,
        timeout: TimeInterval,
        transportFactory: NFSTransportFactory
    ) async throws -> ServiceContextMaterial {
        let parsed = try resolveEndpointAndPrincipal(credentials: credentials, nfsServerHost: nfsServerHost)
        let cname = KerberosASN1.PrincipalName(nameType: 1, components: parsed.userComponents)
        let krbtgt = KerberosASN1.PrincipalName(nameType: 2, components: ["krbtgt", parsed.realm])
        let till = Date().addingTimeInterval(36_000)

        // KDC-OPTIONS: forwardable (bit 1) | renewable (bit 8) | canonicalize (bit 15) -> 0x40810000
        let kdcOptions: UInt32 = 0x4081_0000
        let supportedETypes: [Int32] = [
            KerberosCrypto.EncryptionType.aes256CTS.rawValue,
            KerberosCrypto.EncryptionType.aes128CTS.rawValue,
        ]

        // Step 1: AS-REQ (handle both non-preauth KDCs and KDC_ERR_PREAUTH_REQUIRED = 25 with ETYPE-INFO2 salt)
        let nonce1 = UInt32.random(in: 1...0x7FFF_FFFF)
        let asBody1 = KerberosASN1.encodeKDCReqBody(
            options: kdcOptions,
            cname: cname,
            realm: parsed.realm,
            sname: krbtgt,
            till: till,
            nonce: nonce1,
            etypes: supportedETypes
        )
        let asReq1 = KerberosASN1.encodeKDCReq(msgType: 10, padata: [], reqBodyDER: asBody1)
        let rawASResp1 = try await exchangeKDCTCP(
            host: parsed.kdcHost,
            port: parsed.kdcPort,
            requestDER: asReq1,
            timeout: timeout,
            transportFactory: transportFactory
        )

        let asRep: KerberosASN1.KDCRep
        var preauthKey: KerberosCrypto.SessionKey?

        do {
            asRep = try KerberosASN1.decodeKDCRepOrThrowError(rawASResp1)
        } catch let krbErr as KerberosASN1.KRBErrorInfo where krbErr.errorCode == 25 {
            // KDC_ERR_PREAUTH_REQUIRED (25) -> derive exact key from ETYPE-INFO2 and send PA-ENC-TIMESTAMP
            let derived = try deriveClientKeyFromErrorData(
                errorData: krbErr.errorData,
                password: credentials.password,
                realm: parsed.realm,
                userComponents: parsed.userComponents,
                preferredEType: nil
            )
            preauthKey = derived
            let encTS = try KerberosASN1.encodePAEncTimestamp(clientKey: derived)
            let nonce2 = UInt32.random(in: 1...0x7FFF_FFFF)
            let asBody2 = KerberosASN1.encodeKDCReqBody(
                options: kdcOptions,
                cname: cname,
                realm: parsed.realm,
                sname: krbtgt,
                till: till,
                nonce: nonce2,
                etypes: [derived.etype.rawValue]
            )
            let asReq2 = KerberosASN1.encodeKDCReq(
                msgType: 10,
                padata: [(type: 2, value: encTS)], // PA-ENC-TIMESTAMP = 2
                reqBodyDER: asBody2
            )
            let rawASResp2 = try await exchangeKDCTCP(
                host: parsed.kdcHost,
                port: parsed.kdcPort,
                requestDER: asReq2,
                timeout: timeout,
                transportFactory: transportFactory
            )
            do {
                asRep = try KerberosASN1.decodeKDCRepOrThrowError(rawASResp2)
            } catch let err2 as KerberosASN1.KRBErrorInfo {
                throw mapKRBError(err2)
            }
        } catch let krbErr as KerberosASN1.KRBErrorInfo {
            throw mapKRBError(krbErr)
        }

        // Decrypt AS-REP enc-part (RFC 4120 §5.4.2 key usage 3, fallback usage 8 for older Heimdal KDCs)
        let asDecryptKey: KerberosCrypto.SessionKey
        if let preauthKey, preauthKey.etype.rawValue == asRep.encPart.etype {
            asDecryptKey = preauthKey
        } else {
            asDecryptKey = try deriveClientKeyFromPAData(
                padata: asRep.padata,
                password: credentials.password,
                realm: parsed.realm,
                userComponents: parsed.userComponents,
                targetETypeRaw: asRep.encPart.etype
            )
        }
        let encASPlain: Data
        if let p3 = try? KerberosCrypto.decrypt(key: asDecryptKey, usage: 3, ciphertext: asRep.encPart.cipher) {
            encASPlain = p3
        } else {
            encASPlain = try KerberosCrypto.decrypt(key: asDecryptKey, usage: 8, ciphertext: asRep.encPart.cipher)
        }
        let tgtSessionKey = try KerberosASN1.decodeEncKDCRepSessionKey(encASPlain)

        // Step 2: TGS-REQ for `nfs/<serviceHost>@<REALM>`
        let serviceName = KerberosASN1.PrincipalName(
            nameType: 2,
            components: ["nfs", parsed.serviceHost]
        )
        let tgsNonce = UInt32.random(in: 1...0x7FFF_FFFF)
        let tgsBody = KerberosASN1.encodeKDCReqBody(
            options: kdcOptions,
            cname: nil,
            realm: parsed.realm,
            sname: serviceName,
            till: till,
            nonce: tgsNonce,
            etypes: supportedETypes
        )
        let bodyCksum = try KerberosCrypto.checksum(key: tgtSessionKey, usage: 6, message: tgsBody)
        let tgsAuthPlain = KerberosASN1.encodeAuthenticator(
            crealm: asRep.crealm,
            cname: asRep.cname,
            checksum: (type: tgtSessionKey.etype.checksumType, data: bodyCksum),
            subkey: nil,
            sequenceNumber: nil
        )
        let tgsAuthCipher = try KerberosCrypto.encrypt(key: tgtSessionKey, usage: 7, plaintext: tgsAuthPlain)
        let paTgsAPReq = KerberosASN1.encodeAPReq(
            mutualRequired: false,
            ticketDER: asRep.ticketDER,
            encryptedAuthenticator: .init(etype: tgtSessionKey.etype.rawValue, kvno: nil, cipher: tgsAuthCipher)
        )
        let tgsReq = KerberosASN1.encodeKDCReq(
            msgType: 12,
            padata: [(type: 1, value: paTgsAPReq)], // PA-TGS-REQ = 1
            reqBodyDER: tgsBody
        )
        let rawTGSResp = try await exchangeKDCTCP(
            host: parsed.kdcHost,
            port: parsed.kdcPort,
            requestDER: tgsReq,
            timeout: timeout,
            transportFactory: transportFactory
        )

        let tgsRep: KerberosASN1.KDCRep
        do {
            tgsRep = try KerberosASN1.decodeKDCRepOrThrowError(rawTGSResp)
        } catch let krbErr as KerberosASN1.KRBErrorInfo {
            throw mapKRBError(krbErr)
        }

        let encTGSPlain = try KerberosCrypto.decrypt(key: tgtSessionKey, usage: 8, ciphertext: tgsRep.encPart.cipher)
        let serviceSessionKey = try KerberosASN1.decodeEncKDCRepSessionKey(encTGSPlain)

        // Step 3: Build RFC 4121 §4.1.1 GSS-API InitialContextToken (AP-REQ with mutual auth + initiator subkey)
        let initiatorSubkey = KerberosCrypto.SessionKey(
            etype: serviceSessionKey.etype,
            keyData: KerberosCrypto.randomBytes(count: serviceSessionKey.etype.keyBytes)
        )
        let initSeqNum = UInt32.random(in: 1...0x3FFF_FFFF)

        // RFC 4121 §4.1.1 Checksum 0x8003 (24 bytes):
        // Lgth = 16 (LE) || Bnd = 16 zero bytes || Flags (LE): MUTUAL(0x02) | CONF(0x10) | INTEG(0x20) = 0x32
        // Note RFC 2203 §5.2.1: RPCSEC_GSS omits REPLAY(0x04) and SEQUENCE(0x08) so pipelined RPCs can arrive out of order!
        var gssCksum = Data(repeating: 0, count: 24)
        gssCksum[0] = 0x10 // Lgth = 16
        gssCksum[20] = 0x32 // MUTUAL | CONF | INTEG

        let apAuthPlain = KerberosASN1.encodeAuthenticator(
            crealm: asRep.crealm,
            cname: asRep.cname,
            checksum: (type: 0x8003, data: gssCksum),
            subkey: initiatorSubkey,
            sequenceNumber: initSeqNum
        )
        let apAuthCipher = try KerberosCrypto.encrypt(key: serviceSessionKey, usage: 11, plaintext: apAuthPlain)
        let apReq = KerberosASN1.encodeAPReq(
            mutualRequired: true,
            ticketDER: tgsRep.ticketDER,
            encryptedAuthenticator: .init(etype: serviceSessionKey.etype.rawValue, kvno: nil, cipher: apAuthCipher)
        )
        let gssToken = KerberosASN1.wrapGSSInitialContextToken(apReqDER: apReq)

        return ServiceContextMaterial(
            gssInitialToken: gssToken,
            serviceSessionKey: serviceSessionKey,
            initiatorSubkey: initiatorSubkey,
            initiatorSequenceNumber: initSeqNum
        )
    }

    // MARK: - KDC TCP Framing (RFC 4120 §7.2.2 4-Byte Length Prefix, Compatible with `NFSTransport`!)

    private static func exchangeKDCTCP(
        host: String,
        port: UInt16,
        requestDER: Data,
        timeout: TimeInterval,
        transportFactory: NFSTransportFactory
    ) async throws -> Data {
        // Note: `NWConnectionNFSTransport.sendRecord` sets MSB `0x8000_0000` (ONC RPC record mark),
        // whereas Kerberos KDC TCP framing uses plain 32-bit big-endian length (MSB = 0).
        // Therefore we connect directly via Network.framework for live KDC TCP sockets, and only fall back
        // to `transportFactory` when a mock in-memory test factory overrides it.
        if transportFactory(host, port) is NWConnectionNFSTransport {
            return try await KerberosTCPExchange.sendAndReceive(
                host: host,
                port: port,
                payload: requestDER,
                timeout: timeout
            )
        }
        let t = transportFactory(host, port)
        try await t.connect()
        defer { Task { await t.close() } }
        try await t.sendRecord(requestDER)
        return try await t.receiveRecord()
    }

    // MARK: - Salt, Realm & KDC Resolution

    private struct ResolvedEndpoint {
        let userComponents: [String]
        let realm: String
        let kdcHost: String
        let kdcPort: UInt16
        let serviceHost: String
    }

    private static func resolveEndpointAndPrincipal(
        credentials: NFSKerberosCredentials,
        nfsServerHost: String
    ) throws -> ResolvedEndpoint {
        var rawUser = credentials.principal.trimmingCharacters(in: .whitespacesAndNewlines)
        var realm = credentials.realm?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let atIdx = rawUser.lastIndex(of: "@") {
            let r = String(rawUser[rawUser.index(after: atIdx)...])
            rawUser = String(rawUser[..<atIdx])
            if (realm ?? "").isEmpty, !r.isEmpty {
                realm = r
            }
        } else if let slashIdx = rawUser.firstIndex(of: "\\") {
            let r = String(rawUser[..<slashIdx])
            rawUser = String(rawUser[rawUser.index(after: slashIdx)...])
            if (realm ?? "").isEmpty, !r.isEmpty {
                realm = r
            }
        }

        let krb5Conf = parseLocalKrb5Conf()
        let finalRealm = ((realm?.isEmpty == false ? realm : nil) ?? krb5Conf.defaultRealm ?? "").uppercased()
        guard !rawUser.isEmpty, !finalRealm.isEmpty else {
            throw NFSError.invalidConfiguration("Kerberos principal and realm are required (e.g. user@REALM)")
        }

        let confKDC = krb5Conf.realmKDCs[finalRealm]
        let kdcHost = (credentials.kdcHost?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? confKDC?.host
            ?? nfsServerHost
        let kdcPort = credentials.kdcPort ?? confKDC?.port ?? 88
        let serviceHost = (credentials.serviceHost?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? nfsServerHost

        let userComps = rawUser.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return ResolvedEndpoint(
            userComponents: userComps.isEmpty ? [rawUser] : userComps,
            realm: finalRealm,
            kdcHost: kdcHost,
            kdcPort: kdcPort,
            serviceHost: serviceHost.lowercased()
        )
    }

    private static func deriveClientKeyFromErrorData(
        errorData: Data?,
        password: String,
        realm: String,
        userComponents: [String],
        preferredEType: Int32?
    ) throws -> KerberosCrypto.SessionKey {
        var paList: [(type: Int32, value: Data)] = []
        if let errorData, !errorData.isEmpty {
            var off = 0
            if let seq = try? KerberosASN1.readTLV(errorData, offset: &off), seq.tag == 0x30 {
                paList = (try? KerberosASN1.decodePADataList(seq.value)) ?? []
            }
        }
        return try deriveClientKeyFromPAData(
            padata: paList,
            password: password,
            realm: realm,
            userComponents: userComponents,
            targetETypeRaw: preferredEType
        )
    }

    private static func deriveClientKeyFromPAData(
        padata: [(type: Int32, value: Data)],
        password: String,
        realm: String,
        userComponents: [String],
        targetETypeRaw: Int32?
    ) throws -> KerberosCrypto.SessionKey {
        let defaultSalt = Data((realm + userComponents.joined()).utf8)
        for pa in padata where pa.type == 19 { // PA-ETYPE-INFO2
            let entries = (try? KerberosASN1.decodeETypeInfo2(pa.value)) ?? []
            for entry in entries {
                if let targetETypeRaw, entry.etype != targetETypeRaw { continue }
                guard let etype = KerberosCrypto.EncryptionType(rawValue: entry.etype) else { continue }
                let salt = entry.salt ?? defaultSalt
                var iters: UInt32 = 4096
                if let p = entry.s2kParams, p.count == 4 {
                    let s = p.startIndex
                    iters = (UInt32(p[s]) << 24) | (UInt32(p[s + 1]) << 16) | (UInt32(p[s + 2]) << 8) | UInt32(p[s + 3])
                    if iters == 0 { iters = 4096 }
                }
                return try KerberosCrypto.stringToKey(password: password, salt: salt, iterations: iters, etype: etype)
            }
        }
        let etype = targetETypeRaw.flatMap(KerberosCrypto.EncryptionType.init(rawValue:)) ?? .aes256CTS
        return try KerberosCrypto.stringToKey(password: password, salt: defaultSalt, iterations: 4096, etype: etype)
    }

    private static func mapKRBError(_ err: KerberosASN1.KRBErrorInfo) -> NFSError {
        let detail = err.errorText ?? "KRB-ERROR \(err.errorCode)"
        return .transportError("Kerberos KDC rejected request (\(err.errorCode)): \(detail)", posixCode: EACCES)
    }

    private static func parseLocalKrb5Conf() -> (defaultRealm: String?, realmKDCs: [String: (host: String, port: UInt16?)]) {
        let confPath = ProcessInfo.processInfo.environment["KRB5_CONFIG"] ?? "/etc/krb5.conf"
        guard let text = try? String(contentsOfFile: confPath, encoding: .utf8) else {
            return (nil, [:])
        }
        var defaultRealm: String?
        var realmKDCs: [String: (String, UInt16?)] = [:]
        var currentRealm: String?
        var inRealms = false

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
                .map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            if line.isEmpty { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                inRealms = (line.lowercased() == "[realms]")
                currentRealm = nil
                continue
            }
            if !inRealms, line.lowercased().hasPrefix("default_realm"), let eq = line.firstIndex(of: "=") {
                defaultRealm = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces).uppercased()
            } else if inRealms {
                if line.contains("{") {
                    let name = line.split(separator: "=").first.map(String.init)?.trimmingCharacters(in: .whitespaces).uppercased()
                    currentRealm = name
                } else if line.contains("}") {
                    currentRealm = nil
                } else if let currentRealm,
                          line.lowercased().hasPrefix("kdc"),
                          let eq = line.firstIndex(of: "="),
                          realmKDCs[currentRealm] == nil {
                    let val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                    if let colon = val.lastIndex(of: ":"),
                       let port = UInt16(val[val.index(after: colon)...]) {
                        realmKDCs[currentRealm] = (String(val[..<colon]), port)
                    } else if !val.isEmpty {
                        realmKDCs[currentRealm] = (val, nil)
                    }
                }
            }
        }
        return (defaultRealm, realmKDCs)
    }
}
