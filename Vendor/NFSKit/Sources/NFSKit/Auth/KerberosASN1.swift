import Darwin
import Foundation

/// Pure-Swift 6 ASN.1 DER codec for RFC 4120 Kerberos V5 (`AS-REQ`, `AS-REP`, `TGS-REQ`, `TGS-REP`,
/// `AP-REQ`, `AP-REP`, `KRB-ERROR`, `PA-ENC-TIMESTAMP`, `ETYPE-INFO2`) and RFC 2743 GSS-API tokens.
enum KerberosASN1 {
    // Kerberos v5 OID: 1.2.840.113554.1.2.2
    static let krb5MechOIDTLV = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x12, 0x01, 0x02, 0x02])

    struct PrincipalName: Sendable, Equatable {
        let nameType: Int32 // 1 = NT-PRINCIPAL, 2 = NT-SRV-INST
        let components: [String]
    }

    struct EncryptedData: Sendable {
        let etype: Int32
        let kvno: UInt32?
        let cipher: Data
    }

    struct ETypeInfo2Entry: Sendable {
        let etype: Int32
        let salt: Data?
        let s2kParams: Data?
    }

    struct KDCRep: Sendable {
        let padata: [(type: Int32, value: Data)]
        let crealm: String
        let cname: PrincipalName
        let ticketDER: Data
        let encPart: EncryptedData
    }

    struct KRBErrorInfo: Error, Sendable {
        let errorCode: Int32
        let errorText: String?
        let errorData: Data?
    }

    // MARK: - Low-Level DER Primitives

    static func tlv(tag: UInt8, content: Data) -> Data {
        var out = Data(capacity: 5 + content.count)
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

    static func contextTag(_ num: UInt8, content: Data) -> Data {
        tlv(tag: 0xA0 | num, content: content)
    }

    static func applicationTag(_ num: UInt8, content: Data) -> Data {
        if num < 31 {
            return tlv(tag: 0x60 | num, content: content)
        }
        var out = Data([0x7F, num])
        let lenTLV = tlv(tag: 0x30, content: content)
        out.append(lenTLV.dropFirst())
        return out
    }

    static func sequence(_ items: [Data]) -> Data {
        var body = Data(capacity: items.reduce(0) { $0 + $1.count })
        for item in items { body.append(item) }
        return tlv(tag: 0x30, content: body)
    }

    static func integer(_ val: Int64) -> Data {
        var bytes: [UInt8] = []
        var v = val
        repeat {
            bytes.insert(UInt8(truncatingIfNeeded: v & 0xFF), at: 0)
            v >>= 8
        } while (v != 0 && v != -1) || (v == 0 && (bytes[0] & 0x80) != 0) || (v == -1 && (bytes[0] & 0x80) == 0)
        return tlv(tag: 0x02, content: Data(bytes))
    }

    static func octetString(_ data: Data) -> Data {
        tlv(tag: 0x04, content: data)
    }

    static func generalString(_ str: String) -> Data {
        tlv(tag: 0x1B, content: Data(str.utf8))
    }

    static func kerberosTime(_ date: Date) -> Data {
        var secs = time_t(date.timeIntervalSince1970)
        var tmVal = tm()
        gmtime_r(&secs, &tmVal)
        let str = String(
            format: "%04d%02d%02d%02d%02d%02dZ",
            Int(tmVal.tm_year) + 1900,
            Int(tmVal.tm_mon) + 1,
            Int(tmVal.tm_mday),
            Int(tmVal.tm_hour),
            Int(tmVal.tm_min),
            Int(tmVal.tm_sec)
        )
        return tlv(tag: 0x18, content: Data(str.utf8))
    }

    static func kerberosFlags(_ bits32: UInt32) -> Data {
        var body = Data(capacity: 5)
        body.append(0x00) // 0 unused bits in 32-bit KerberosFlags
        var be = bits32.bigEndian
        withUnsafeBytes(of: &be) { body.append(contentsOf: $0) }
        return tlv(tag: 0x03, content: body)
    }

    struct TLVNode {
        let tag: UInt8
        let value: Data
        let rawTLV: Data
    }

    static func readTLV(_ data: Data, offset: inout Int) throws -> TLVNode {
        guard offset + 2 <= data.count else {
            throw NFSError.malformedPacket("Truncated Kerberos ASN.1 DER")
        }
        let s = data.startIndex
        let startOffset = offset
        let firstTag = data[s + offset]
        offset += 1
        var tag = firstTag
        if (firstTag & 0x1F) == 0x1F {
            // High-tag-number form (e.g. [APPLICATION 31+])
            var tagNum: UInt8 = 0
            while offset < data.count {
                let b = data[s + offset]
                offset += 1
                tagNum = (tagNum << 7) | (b & 0x7F)
                if (b & 0x80) == 0 { break }
            }
            tag = tagNum
        }
        guard offset < data.count else {
            throw NFSError.malformedPacket("Truncated ASN.1 length")
        }
        let lenByte = data[s + offset]
        offset += 1
        var len = 0
        if (lenByte & 0x80) == 0 {
            len = Int(lenByte)
        } else {
            let count = Int(lenByte & 0x7F)
            guard count >= 1, count <= 4, offset + count <= data.count else {
                throw NFSError.malformedPacket("Invalid ASN.1 DER length byte \(lenByte)")
            }
            for _ in 0..<count {
                len = (len << 8) | Int(data[s + offset])
                offset += 1
            }
        }
        guard len >= 0, offset + len <= data.count else {
            throw NFSError.malformedPacket("ASN.1 DER value exceeds packet bounds")
        }
        let val = data.subdata(in: (s + offset)..<(s + offset + len))
        offset += len
        let raw = data.subdata(in: (s + startOffset)..<(s + offset))
        return TLVNode(tag: tag, value: val, rawTLV: raw)
    }

    static func readChildren(of sequenceData: Data) throws -> [TLVNode] {
        var nodes: [TLVNode] = []
        var off = 0
        while off < sequenceData.count {
            nodes.append(try readTLV(sequenceData, offset: &off))
        }
        return nodes
    }

    static func readInt64(_ intNode: TLVNode) throws -> Int64 {
        guard intNode.tag == 0x02, !intNode.value.isEmpty, intNode.value.count <= 8 else {
            throw NFSError.malformedPacket("Invalid ASN.1 INTEGER")
        }
        let first = intNode.value[intNode.value.startIndex]
        var acc: Int64 = (first & 0x80) != 0 ? -1 : 0
        for b in intNode.value {
            acc = (acc << 8) | Int64(b)
        }
        return acc
    }

    static func unwrapSingleChild(_ node: TLVNode) throws -> TLVNode {
        var off = 0
        return try readTLV(node.value, offset: &off)
    }

    // MARK: - Kerberos Structured Encoders

    static func encodePrincipalName(_ p: PrincipalName) -> Data {
        sequence([
            contextTag(0, content: integer(Int64(p.nameType))),
            contextTag(1, content: sequence(p.components.map(generalString))),
        ])
    }

    static func encodeEncryptedData(etype: Int32, kvno: UInt32? = nil, cipher: Data) -> Data {
        var fields = [contextTag(0, content: integer(Int64(etype)))]
        if let kvno {
            fields.append(contextTag(1, content: integer(Int64(kvno))))
        }
        fields.append(contextTag(2, content: octetString(cipher)))
        return sequence(fields)
    }

    static func encodeEncryptionKey(_ key: KerberosCrypto.SessionKey) -> Data {
        sequence([
            contextTag(0, content: integer(Int64(key.etype.rawValue))),
            contextTag(1, content: octetString(key.keyData)),
        ])
    }

    static func encodePAData(type: Int32, value: Data) -> Data {
        sequence([
            contextTag(1, content: integer(Int64(type))),
            contextTag(2, content: octetString(value)),
        ])
    }

    static func encodePAEncTimestamp(now: Date = Date(), clientKey: KerberosCrypto.SessionKey) throws -> Data {
        let usec = Int64((now.timeIntervalSince1970.truncatingRemainder(dividingBy: 1)) * 1_000_000)
        let tsEnc = sequence([
            contextTag(0, content: kerberosTime(now)),
            contextTag(1, content: integer(max(0, min(999_999, usec)))),
        ])
        let cipher = try KerberosCrypto.encrypt(key: clientKey, usage: 1, plaintext: tsEnc)
        return encodeEncryptedData(etype: clientKey.etype.rawValue, cipher: cipher)
    }

    static func encodeKDCReqBody(
        options: UInt32,
        cname: PrincipalName?,
        realm: String,
        sname: PrincipalName,
        till: Date,
        nonce: UInt32,
        etypes: [Int32]
    ) -> Data {
        var items: [Data] = [
            contextTag(0, content: kerberosFlags(options)),
        ]
        if let cname {
            items.append(contextTag(1, content: encodePrincipalName(cname)))
        }
        items.append(contextTag(2, content: generalString(realm)))
        items.append(contextTag(3, content: encodePrincipalName(sname)))
        items.append(contextTag(5, content: kerberosTime(till)))
        items.append(contextTag(7, content: integer(Int64(nonce))))
        items.append(contextTag(8, content: sequence(etypes.map { integer(Int64($0)) })))
        return sequence(items)
    }

    static func encodeKDCReq(
        msgType: UInt8, // 10 = AS-REQ, 12 = TGS-REQ
        padata: [(type: Int32, value: Data)],
        reqBodyDER: Data
    ) -> Data {
        var fields: [Data] = [
            contextTag(1, content: integer(5)),
            contextTag(2, content: integer(Int64(msgType))),
        ]
        if !padata.isEmpty {
            fields.append(contextTag(3, content: sequence(padata.map { encodePAData(type: $0.type, value: $0.value) })))
        }
        fields.append(contextTag(4, content: reqBodyDER))
        return applicationTag(msgType, content: sequence(fields))
    }

    static func encodeAuthenticator(
        crealm: String,
        cname: PrincipalName,
        checksum: (type: Int32, data: Data)?,
        now: Date = Date(),
        subkey: KerberosCrypto.SessionKey?,
        sequenceNumber: UInt32?
    ) -> Data {
        let usec = Int64((now.timeIntervalSince1970.truncatingRemainder(dividingBy: 1)) * 1_000_000)
        var items: [Data] = [
            contextTag(0, content: integer(5)),
            contextTag(1, content: generalString(crealm)),
            contextTag(2, content: encodePrincipalName(cname)),
        ]
        if let checksum {
            let cksumSeq = sequence([
                contextTag(0, content: integer(Int64(checksum.type))),
                contextTag(1, content: octetString(checksum.data)),
            ])
            items.append(contextTag(3, content: cksumSeq))
        }
        items.append(contextTag(4, content: integer(max(0, min(999_999, usec)))))
        items.append(contextTag(5, content: kerberosTime(now)))
        if let subkey {
            items.append(contextTag(6, content: encodeEncryptionKey(subkey)))
        }
        if let sequenceNumber {
            items.append(contextTag(7, content: integer(Int64(sequenceNumber))))
        }
        return applicationTag(2, content: sequence(items))
    }

    static func encodeAPReq(
        mutualRequired: Bool,
        ticketDER: Data,
        encryptedAuthenticator: EncryptedData
    ) -> Data {
        let apOpts: UInt32 = mutualRequired ? 0x2000_0000 : 0
        let seq = sequence([
            contextTag(0, content: integer(5)),
            contextTag(1, content: integer(14)),
            contextTag(2, content: kerberosFlags(apOpts)),
            contextTag(3, content: ticketDER),
            contextTag(4, content: encodeEncryptedData(
                etype: encryptedAuthenticator.etype,
                kvno: encryptedAuthenticator.kvno,
                cipher: encryptedAuthenticator.cipher
            )),
        ])
        return applicationTag(14, content: seq)
    }

    /// Wraps `AP-REQ` into RFC 2743 §3.1 / RFC 4121 §4.1 GSS-API InitialContextToken (`0x60 ... [0x01, 0x00] || AP-REQ`).
    static func wrapGSSInitialContextToken(apReqDER: Data) -> Data {
        var inner = Data(capacity: krb5MechOIDTLV.count + 2 + apReqDER.count)
        inner.append(krb5MechOIDTLV)
        inner.append(contentsOf: [0x01, 0x00])
        inner.append(apReqDER)
        return tlv(tag: 0x60, content: inner)
    }

    // MARK: - Kerberos Structured Decoders

    static func decodeKDCRepOrThrowError(_ data: Data) throws -> KDCRep {
        var off = 0
        let app = try readTLV(data, offset: &off)
        if app.tag == 0x7E || app.tag == 30 {
            throw try decodeKRBError(app)
        }
        guard app.tag == 0x6B || app.tag == 0x6D else {
            throw NFSError.malformedPacket("Unexpected KDC reply tag 0x\(String(app.tag, radix: 16))")
        }
        let seq = try unwrapSingleChild(app)
        guard seq.tag == 0x30 else {
            throw NFSError.malformedPacket("Expected KDC-REP SEQUENCE")
        }
        var padata: [(Int32, Data)] = []
        var crealm = ""
        var cname = PrincipalName(nameType: 1, components: [])
        var ticketDER = Data()
        var encPart: EncryptedData?

        for field in try readChildren(of: seq.value) {
            switch field.tag {
            case 0xA2:
                padata = try decodePADataList(try unwrapSingleChild(field).value)
            case 0xA3:
                let strNode = try unwrapSingleChild(field)
                crealm = String(decoding: strNode.value, as: UTF8.self)
            case 0xA4:
                cname = try decodePrincipalName(try unwrapSingleChild(field))
            case 0xA5:
                ticketDER = try unwrapSingleChild(field).rawTLV
            case 0xA6:
                encPart = try decodeEncryptedData(try unwrapSingleChild(field))
            default:
                break
            }
        }
        guard !ticketDER.isEmpty, let encPart else {
            throw NFSError.malformedPacket("Incomplete KDC-REP fields")
        }
        return KDCRep(padata: padata, crealm: crealm, cname: cname, ticketDER: ticketDER, encPart: encPart)
    }

    static func decodeEncKDCRepSessionKey(_ plainDER: Data) throws -> KerberosCrypto.SessionKey {
        var off = 0
        let outer = try readTLV(plainDER, offset: &off)
        let seqNode = outer.tag == 0x30 ? outer : try unwrapSingleChild(outer)
        guard seqNode.tag == 0x30 else {
            throw NFSError.malformedPacket("Expected EncKDCRepPart SEQUENCE")
        }
        for field in try readChildren(of: seqNode.value) where field.tag == 0xA0 {
            return try decodeEncryptionKey(try unwrapSingleChild(field))
        }
        throw NFSError.malformedPacket("Missing session key in EncKDCRepPart")
    }

    static func decodeETypeInfo2(_ der: Data) throws -> [ETypeInfo2Entry] {
        var off = 0
        let seq = try readTLV(der, offset: &off)
        guard seq.tag == 0x30 else { return [] }
        var entries: [ETypeInfo2Entry] = []
        for item in try readChildren(of: seq.value) where item.tag == 0x30 {
            var etype: Int32?
            var salt: Data?
            var params: Data?
            for f in try readChildren(of: item.value) {
                switch f.tag {
                case 0xA0: etype = Int32(try readInt64(try unwrapSingleChild(f)))
                case 0xA1: salt = try unwrapSingleChild(f).value
                case 0xA2: params = try unwrapSingleChild(f).value
                default: break
                }
            }
            if let etype {
                entries.append(ETypeInfo2Entry(etype: etype, salt: salt, s2kParams: params))
            }
        }
        return entries
    }

    static func decodePADataList(_ seqBody: Data) throws -> [(type: Int32, value: Data)] {
        var list: [(Int32, Data)] = []
        for pa in try readChildren(of: seqBody) where pa.tag == 0x30 {
            var pType: Int32?
            var pVal: Data?
            for f in try readChildren(of: pa.value) {
                if f.tag == 0xA1 { pType = Int32(try readInt64(try unwrapSingleChild(f))) }
                if f.tag == 0xA2 { pVal = try unwrapSingleChild(f).value }
            }
            if let pType, let pVal {
                list.append((pType, pVal))
            }
        }
        return list
    }

    /// Unwraps RFC 2743 GSS response token (`0x60 ... [0x02, 0x00] || AP-REP`) or raw `AP-REP` and decrypts `EncAPRepPart`.
    static func decodeGSSAPRepSubkey(
        gssResponseToken: Data,
        serviceSessionKey: KerberosCrypto.SessionKey
    ) throws -> (subkey: KerberosCrypto.SessionKey?, sequenceNumber: UInt32?) {
        let apRepDER: Data
        if gssResponseToken.first == 0x60 {
            var off = 0
            let app = try readTLV(gssResponseToken, offset: &off)
            var innerOff = 0
            let oid = try readTLV(app.value, offset: &innerOff)
            guard oid.tag == 0x06, innerOff + 2 <= app.value.count else {
                throw NFSError.malformedPacket("Invalid GSS response token header")
            }
            let s = app.value.startIndex
            let tok0 = app.value[s + innerOff]
            let tok1 = app.value[s + innerOff + 1]
            innerOff += 2
            let body = app.value.subdata(in: (s + innerOff)..<app.value.endIndex)
            if tok0 == 0x03 && tok1 == 0x00 {
                var eOff = 0
                let errNode = try readTLV(body, offset: &eOff)
                let err = try decodeKRBError(errNode)
                throw NFSError.transportError(
                    "NFS server returned Kerberos error \(err.errorCode) (\(err.errorText ?? "AP-ERR"))",
                    posixCode: EACCES
                )
            }
            guard tok0 == 0x02 && tok1 == 0x00 else {
                throw NFSError.malformedPacket("Unexpected GSS token ID [\(tok0), \(tok1)]")
            }
            apRepDER = body
        } else {
            apRepDER = gssResponseToken
        }

        var off = 0
        let apRep = try readTLV(apRepDER, offset: &off)
        guard apRep.tag == 0x6F else {
            throw NFSError.malformedPacket("Expected KRB_AP_REP (0x6F), got 0x\(String(apRep.tag, radix: 16))")
        }
        let seq = try unwrapSingleChild(apRep)
        var encPart: EncryptedData?
        for f in try readChildren(of: seq.value) where f.tag == 0xA2 {
            encPart = try decodeEncryptedData(try unwrapSingleChild(f))
        }
        guard let encPart else {
            throw NFSError.malformedPacket("Missing enc-part in AP-REP")
        }

        let plain = try KerberosCrypto.decrypt(key: serviceSessionKey, usage: 12, ciphertext: encPart.cipher)
        var pOff = 0
        let encNode = try readTLV(plain, offset: &pOff)
        let innerSeq = encNode.tag == 0x30 ? encNode : try unwrapSingleChild(encNode)
        var subkey: KerberosCrypto.SessionKey?
        var seqNum: UInt32?
        for f in try readChildren(of: innerSeq.value) {
            if f.tag == 0xA2 {
                subkey = try? decodeEncryptionKey(try unwrapSingleChild(f))
            } else if f.tag == 0xA3 {
                let v = try readInt64(try unwrapSingleChild(f))
                seqNum = UInt32(truncatingIfNeeded: v)
            }
        }
        return (subkey, seqNum)
    }

    private static func decodePrincipalName(_ seqNode: TLVNode) throws -> PrincipalName {
        var nt: Int32 = 1
        var comps: [String] = []
        for f in try readChildren(of: seqNode.value) {
            if f.tag == 0xA0 {
                nt = Int32(try readInt64(try unwrapSingleChild(f)))
            } else if f.tag == 0xA1 {
                let listSeq = try unwrapSingleChild(f)
                for s in try readChildren(of: listSeq.value) {
                    comps.append(String(decoding: s.value, as: UTF8.self))
                }
            }
        }
        return PrincipalName(nameType: nt, components: comps)
    }

    private static func decodeEncryptedData(_ seqNode: TLVNode) throws -> EncryptedData {
        var etype: Int32?
        var kvno: UInt32?
        var cipher: Data?
        for f in try readChildren(of: seqNode.value) {
            switch f.tag {
            case 0xA0: etype = Int32(try readInt64(try unwrapSingleChild(f)))
            case 0xA1: kvno = UInt32(truncatingIfNeeded: try readInt64(try unwrapSingleChild(f)))
            case 0xA2: cipher = try unwrapSingleChild(f).value
            default: break
            }
        }
        guard let etype, let cipher else {
            throw NFSError.malformedPacket("Incomplete Kerberos EncryptedData")
        }
        return EncryptedData(etype: etype, kvno: kvno, cipher: cipher)
    }

    private static func decodeEncryptionKey(_ seqNode: TLVNode) throws -> KerberosCrypto.SessionKey {
        var kt: Int32?
        var kv: Data?
        for f in try readChildren(of: seqNode.value) {
            if f.tag == 0xA0 { kt = Int32(try readInt64(try unwrapSingleChild(f))) }
            if f.tag == 0xA1 { kv = try unwrapSingleChild(f).value }
        }
        guard let kt, let kv, let etype = KerberosCrypto.EncryptionType(rawValue: kt), kv.count == etype.keyBytes else {
            throw NFSError.rpcFailure("Unsupported Kerberos session key etype \(kt ?? -1)")
        }
        return KerberosCrypto.SessionKey(etype: etype, keyData: kv)
    }

    private static func decodeKRBError(_ appNode: TLVNode) throws -> KRBErrorInfo {
        let seq = try unwrapSingleChild(appNode)
        var code: Int32 = -1
        var text: String?
        var edata: Data?
        for f in try readChildren(of: seq.value) {
            switch f.tag {
            case 0xA6: code = Int32(try readInt64(try unwrapSingleChild(f)))
            case 0xAB: text = String(decoding: try unwrapSingleChild(f).value, as: UTF8.self)
            case 0xAC: edata = try unwrapSingleChild(f).value
            default: break
            }
        }
        return KRBErrorInfo(errorCode: code, errorText: text, errorData: edata)
    }
}
