import Darwin
import Foundation
import Network
#if canImport(GSS)
import GSS
#endif

/// Dedicated RFC 4120 §7.2.2 4-byte length-prefixed TCP exchange for Kerberos KDC requests.
enum KerberosTCPExchange {
    static let maxKDCMessageBytes = 1_048_576

    static func sendAndReceive(
        host: String,
        port: UInt16,
        payload: Data,
        timeout: TimeInterval
    ) async throws -> Data {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NFSError.invalidConfiguration("Invalid KDC TCP port \(port)")
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: NWParameters(tls: nil, tcp: tcp))
        let queue = DispatchQueue(label: "nfskit.kdc.\(UUID().uuidString)")
        defer {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }

        let connectBox = KDCConnectBox()
        let deadline = max(1.0, timeout)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                connectBox.install(cont)
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connectBox.resumeOnce(.success(()))
                    case .failed(let err):
                        connectBox.resumeOnce(.failure(NFSError.transportError("KDC connect failed: \(err)", posixCode: ECONNREFUSED)))
                    case .cancelled:
                        connectBox.resumeOnce(.failure(NFSError.transportClosed))
                    default:
                        break
                    }
                }
                conn.start(queue: queue)
                queue.asyncAfter(deadline: .now() + deadline) {
                    if connectBox.resumeOnce(.failure(NFSError.timeout("Kerberos KDC \(host):\(port)"))) {
                        conn.cancel()
                    }
                }
            }
        } onCancel: {
            if connectBox.resumeOnce(.failure(CancellationError())) {
                conn.cancel()
            }
        }

        var framed = Data(capacity: 4 + payload.count)
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { framed.append(contentsOf: $0) }
        framed.append(payload)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: framed, completion: .contentProcessed { err in
                if let err {
                    cont.resume(throwing: NFSError.transportError("KDC send failed: \(err)", posixCode: EIO))
                } else {
                    cont.resume(returning: ())
                }
            })
        }

        let hdr = try await readExact(count: 4, from: conn)
        let s = hdr.startIndex
        let msgLen = Int((UInt32(hdr[s]) << 24) | (UInt32(hdr[s + 1]) << 16) | (UInt32(hdr[s + 2]) << 8) | UInt32(hdr[s + 3]))
        guard msgLen > 0, msgLen <= maxKDCMessageBytes else {
            throw NFSError.malformedPacket("Invalid Kerberos KDC TCP reply length \(msgLen)")
        }
        return try await readExact(count: msgLen, from: conn)
    }

    private static func readExact(count: Int, from conn: NWConnection) async throws -> Data {
        var buf = Data(capacity: count)
        while buf.count < count {
            let needed = count - buf.count
            let chunk = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                conn.receive(minimumIncompleteLength: 1, maximumLength: needed) { data, _, isComplete, err in
                    if let err {
                        cont.resume(throwing: NFSError.transportError("KDC recv failed: \(err)", posixCode: EIO))
                    } else if let data, !data.isEmpty {
                        cont.resume(returning: data)
                    } else if isComplete {
                        cont.resume(throwing: NFSError.transportClosed)
                    } else {
                        cont.resume(returning: Data())
                    }
                }
            }
            buf.append(chunk)
        }
        return buf
    }
}

private final class KDCConnectBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Void, Error>?
    private var early: Result<Void, Error>?

    func install(_ c: CheckedContinuation<Void, Error>) {
        let imm: Result<Void, Error>? = lock.withLock {
            if let early { self.early = nil; return early }
            self.cont = c
            return nil
        }
        if let imm { c.resume(with: imm) }
    }

    @discardableResult
    func resumeOnce(_ res: Result<Void, Error>) -> Bool {
        let c: CheckedContinuation<Void, Error>? = lock.withLock {
            if let existing = cont { cont = nil; return existing }
            if early == nil { early = res }
            return nil
        }
        guard let c else { return false }
        c.resume(with: res)
        return true
    }
}

/// RFC 2203 / RFC 5403 `RPCSEC_GSS` v1 (`authFlavor = 6`) session managing context establishment (`INIT`),
/// `seq_window` flow control, header MIC verifiers, and `krb5` / `krb5i` / `krb5p` payload protection.
public actor RPCSECGSSSession {
    public static let authFlavor: UInt32 = 6
    public static let gssVersion: UInt32 = 1

    public static let procData: UInt32         = 0
    public static let procInit: UInt32         = 1
    public static let procContinueInit: UInt32 = 2
    public static let procDestroy: UInt32      = 3

    /// RFC 2623 Kerberos v5 RPCSEC_GSS pseudo-flavors advertised in `MOUNT` and `SECINFO`.
    public static let pseudoFlavorKrb5: UInt32  = 390_003
    public static let pseudoFlavorKrb5i: UInt32 = 390_004
    public static let pseudoFlavorKrb5p: UInt32 = 390_005

    enum ServiceWireCode: UInt32, Sendable {
        case none      = 1 // sec=krb5
        case integrity = 2 // sec=krb5i
        case privacy   = 3 // sec=krb5p
    }

    private enum MechanismEngine {
        case pureSwift(
            contextKey: KerberosCrypto.SessionKey,
            hasAcceptorSubkey: Bool,
            nextGSSSeq: UInt64
        )
        #if canImport(GSS)
        case systemGSS(SystemGSSBox)
        #endif
    }

    public let security: NFSKerberosSecurity
    private let serviceCode: ServiceWireCode
    private var contextHandle = Data()
    private var seqWindow: UInt32 = 32
    private var maxInFlight: Int = 16
    private var inFlightCount: Int = 0
    private var windowWaiters: [CheckedContinuation<Void, Never>] = []
    private var nextRPCSeqNum: UInt32 = 1
    private var engine: MechanismEngine?

    public init(security: NFSKerberosSecurity) throws {
        switch security {
        case .krb5:
            self.security = .krb5
            self.serviceCode = .none
        case .krb5i:
            self.security = .krb5i
            self.serviceCode = .integrity
        case .krb5p:
            self.security = .krb5p
            self.serviceCode = .privacy
        case .auto:
            throw NFSError.invalidConfiguration("Concrete RPCSEC_GSS security level (.krb5/.krb5i/.krb5p) required")
        }
    }

    public static func security(forPseudoFlavor flavor: UInt32) -> NFSKerberosSecurity? {
        switch flavor {
        case pseudoFlavorKrb5:  return .krb5
        case pseudoFlavorKrb5i: return .krb5i
        case pseudoFlavorKrb5p: return .krb5p
        default: return nil
        }
    }

    public static func hasSystemKerberosTicket() -> Bool {
        #if canImport(GSS)
        return SystemGSSBox.hasDefaultTicket()
        #else
        return false
        #endif
    }

    // MARK: - Context Establishment (`RPCSEC_GSS_INIT`) & Destruction (`RPCSEC_GSS_DESTROY`)

    public func establish(
        on rpc: NFSRPCConnection,
        nfsServerHost: String,
        program: UInt32,
        version: UInt32,
        credentials: NFSKerberosCredentials?,
        timeout: TimeInterval,
        transportFactory: NFSTransportFactory
    ) async throws {
        if let credentials, !credentials.principal.isEmpty, !credentials.password.isEmpty {
            try await establishPureSwift(
                on: rpc,
                nfsServerHost: nfsServerHost,
                program: program,
                version: version,
                credentials: credentials,
                timeout: timeout,
                transportFactory: transportFactory
            )
            return
        }

        #if canImport(GSS)
        try await establishSystemGSS(
            on: rpc,
            nfsServerHost: credentials?.serviceHost ?? nfsServerHost,
            principal: credentials?.principal,
            program: program,
            version: version,
            timeout: timeout
        )
        #else
        throw NFSError.invalidConfiguration("Kerberos principal and password are required on platforms without GSS.framework")
        #endif
    }

    private func establishPureSwift(
        on rpc: NFSRPCConnection,
        nfsServerHost: String,
        program: UInt32,
        version: UInt32,
        credentials: NFSKerberosCredentials,
        timeout: TimeInterval,
        transportFactory: NFSTransportFactory
    ) async throws {
        let material = try await KerberosKDCClient.acquireNFSInitialToken(
            credentials: credentials,
            nfsServerHost: nfsServerHost,
            timeout: timeout,
            transportFactory: transportFactory
        )

        let credBody = Self.encodeCredBody(
            gssProc: Self.procInit,
            seqNum: 0,
            service: serviceCode.rawValue,
            handle: Data()
        )
        var argWriter = XDRWriter(capacity: 8 + material.gssInitialToken.count)
        argWriter.writeOpaque(material.gssInitialToken)

        let rawReply = try await rpc.callRawAuth(
            program: program,
            version: version,
            procedure: 0, // NULL procedure carries RPCSEC_GSS_INIT
            credFlavor: Self.authFlavor,
            credBody: credBody,
            verfFlavor: ONCRPCMessage.authNone,
            verfBody: Data(),
            arguments: argWriter.data,
            timeout: timeout
        )

        var r = XDRReader(data: rawReply.payload)
        let handle = try r.readOpaque(maxLength: 256)
        let gssMajor = try r.readUInt32()
        let gssMinor = try r.readUInt32()
        guard gssMajor == 0 else {
            throw NFSError.transportError(
                "RPCSEC_GSS_INIT rejected by NFS server (major=\(gssMajor), minor=\(gssMinor))",
                posixCode: EACCES
            )
        }
        let window = max(1, try r.readUInt32())
        let respToken = try r.readOpaque(maxLength: 65_536)

        var finalKey = material.initiatorSubkey
        var usesAcceptorSubkey = false
        if !respToken.isEmpty {
            let apRepInfo = try KerberosASN1.decodeGSSAPRepSubkey(
                gssResponseToken: respToken,
                serviceSessionKey: material.serviceSessionKey
            )
            if let acceptorKey = apRepInfo.subkey {
                finalKey = acceptorKey
                usesAcceptorSubkey = true
            }
        }

        // RFC 2203 §5.2.2: Server reply verifier on INIT is GetMIC(XDR(uint32(seq_window))).
        // Note: Historical MIT krb5 / libtirpc / libntirpc 1.x `svc_auth_gss.c` omitted `htonl(gr.gr_win)` on INIT
        // (signing 4-byte little-endian `seq_window` on x86_64), while Linux knfsd & modern servers sign big-endian XDR.
        if rawReply.verifierFlavor == Self.authFlavor, !rawReply.verifierBody.isEmpty {
            var winBE = Data(capacity: 4)
            var be = window.bigEndian
            withUnsafeBytes(of: &be) { winBE.append(contentsOf: $0) }
            do {
                try KerberosCrypto.verifyMICToken(
                    key: finalKey,
                    expectFromAcceptor: true,
                    acceptorSubkey: usesAcceptorSubkey,
                    message: winBE,
                    micToken: rawReply.verifierBody
                )
            } catch {
                var winLE = Data(capacity: 4)
                var le = window.littleEndian
                withUnsafeBytes(of: &le) { winLE.append(contentsOf: $0) }
                try KerberosCrypto.verifyMICToken(
                    key: finalKey,
                    expectFromAcceptor: true,
                    acceptorSubkey: usesAcceptorSubkey,
                    message: winLE,
                    micToken: rawReply.verifierBody
                )
            }
        }

        self.contextHandle = handle
        self.seqWindow = window
        self.maxInFlight = max(1, min(32, Int(window) / 2))
        self.nextRPCSeqNum = 1
        self.engine = .pureSwift(
            contextKey: finalKey,
            hasAcceptorSubkey: usesAcceptorSubkey,
            nextGSSSeq: UInt64(material.initiatorSequenceNumber)
        )
    }

    public func destroy(
        on rpc: NFSRPCConnection,
        program: UInt32,
        version: UInt32,
        timeout: TimeInterval
    ) async {
        guard engine != nil, !contextHandle.isEmpty else { return }
        let seq = allocateRPCSeqNum()
        let credBody = Self.encodeCredBody(
            gssProc: Self.procDestroy,
            seqNum: seq,
            service: serviceCode.rawValue,
            handle: contextHandle
        )
        let xid = await rpc.allocateNextXID()
        let header = ONCRPCMessage.encodeCallHeaderThroughCred(
            xid: xid,
            program: program,
            version: version,
            procedure: 0,
            credFlavor: Self.authFlavor,
            credBody: credBody
        )
        if let mic = try? getMIC(for: header) {
            var pkt = XDRWriter(capacity: header.count + 12 + mic.count)
            pkt.writeRawBytes(header)
            pkt.writeUInt32(Self.authFlavor)
            pkt.writeOpaque(mic)
            _ = try? await rpc.sendPrebuiltCall(xid: xid, encodedCall: pkt.data, timeout: min(3, timeout))
        }
        self.engine = nil
        self.contextHandle = Data()
    }

    // MARK: - Windowed `RPCSEC_GSS_DATA` Call Framing & Reply Verification

    func acquireWindowSlot() async {
        if inFlightCount < maxInFlight {
            inFlightCount += 1
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            windowWaiters.append(cont)
        }
    }

    func releaseWindowSlot() {
        if !windowWaiters.isEmpty {
            let next = windowWaiters.removeFirst()
            next.resume()
        } else {
            inFlightCount = max(0, inFlightCount - 1)
        }
    }

    func buildProtectedCall(
        xid: UInt32,
        program: UInt32,
        version: UInt32,
        procedure: UInt32,
        arguments: Data
    ) throws -> (seqNum: UInt32, encodedCall: Data) {
        let seqNum = allocateRPCSeqNum()
        let credBody = Self.encodeCredBody(
            gssProc: Self.procData,
            seqNum: seqNum,
            service: serviceCode.rawValue,
            handle: contextHandle
        )
        let header = ONCRPCMessage.encodeCallHeaderThroughCred(
            xid: xid,
            program: program,
            version: version,
            procedure: procedure,
            credFlavor: Self.authFlavor,
            credBody: credBody
        )
        let headerMIC = try getMIC(for: header)

        let protectedBody: Data
        switch serviceCode {
        case .none:
            protectedBody = arguments

        case .integrity:
            var integInner = XDRWriter(capacity: 4 + arguments.count)
            integInner.writeUInt32(seqNum)
            integInner.writeRawBytes(arguments)
            let bodyMIC = try getMIC(for: integInner.data)
            var integOuter = XDRWriter(capacity: 12 + integInner.data.count + bodyMIC.count)
            integOuter.writeOpaque(integInner.data)
            integOuter.writeOpaque(bodyMIC)
            protectedBody = integOuter.data

        case .privacy:
            var privInner = XDRWriter(capacity: 4 + arguments.count)
            privInner.writeUInt32(seqNum)
            privInner.writeRawBytes(arguments)
            let wrapped = try wrapConfidential(plaintext: privInner.data)
            var privOuter = XDRWriter(capacity: 8 + wrapped.count)
            privOuter.writeOpaque(wrapped)
            protectedBody = privOuter.data
        }

        var full = XDRWriter(capacity: header.count + 12 + headerMIC.count + protectedBody.count)
        full.writeRawBytes(header)
        full.writeUInt32(Self.authFlavor)
        full.writeOpaque(headerMIC)
        full.writeRawBytes(protectedBody)
        return (seqNum, full.data)
    }

    func verifyAndUnwrapReply(
        seqNum: UInt32,
        decodedReply: ONCRPCMessage.DecodedReply
    ) throws -> Data {
        var seqXDR = XDRWriter(capacity: 4)
        seqXDR.writeUInt32(seqNum)
        guard decodedReply.verifierFlavor == Self.authFlavor else {
            throw NFSError.rpcFailure("Expected RPCSEC_GSS reply verifier (6), got \(decodedReply.verifierFlavor)")
        }
        try verifyMIC(message: seqXDR.data, micToken: decodedReply.verifierBody)

        switch serviceCode {
        case .none:
            return decodedReply.payload

        case .integrity:
            var r = XDRReader(data: decodedReply.payload)
            let integData = try r.readOpaque(maxLength: NWConnectionNFSTransport.maxRecordBytes)
            let checksum = try r.readOpaque(maxLength: 4096)
            try verifyMIC(message: integData, micToken: checksum)
            guard integData.count >= 4 else {
                throw NFSError.malformedPacket("Truncated rpc_gss_integ_data reply")
            }
            var ir = XDRReader(data: integData)
            let replySeq = try ir.readUInt32()
            guard replySeq == seqNum else {
                throw NFSError.rpcFailure("RPCSEC_GSS integrity sequence mismatch (\(replySeq) != \(seqNum))")
            }
            return Data(integData.dropFirst(4))

        case .privacy:
            var r = XDRReader(data: decodedReply.payload)
            let privToken = try r.readOpaque(maxLength: NWConnectionNFSTransport.maxRecordBytes)
            let plain = try unwrapConfidential(wrapToken: privToken)
            guard plain.count >= 4 else {
                throw NFSError.malformedPacket("Truncated rpc_gss_priv_data plaintext")
            }
            var pr = XDRReader(data: plain)
            let replySeq = try pr.readUInt32()
            guard replySeq == seqNum else {
                throw NFSError.rpcFailure("RPCSEC_GSS privacy sequence mismatch (\(replySeq) != \(seqNum))")
            }
            return Data(plain.dropFirst(4))
        }
    }

    // MARK: - Internal GSS Operations

    private func allocateRPCSeqNum() -> UInt32 {
        let s = nextRPCSeqNum
        nextRPCSeqNum &+= 1
        if nextRPCSeqNum == 0 || nextRPCSeqNum >= 0x8000_0000 {
            nextRPCSeqNum = 1
        }
        return s
    }

    private static func encodeCredBody(
        gssProc: UInt32,
        seqNum: UInt32,
        service: UInt32,
        handle: Data
    ) -> Data {
        var w = XDRWriter(capacity: 24 + handle.count)
        w.writeUInt32(gssVersion)
        w.writeUInt32(gssProc)
        w.writeUInt32(seqNum)
        w.writeUInt32(service)
        w.writeOpaque(handle)
        return w.data
    }

    private func getMIC(for message: Data) throws -> Data {
        guard let current = engine else { throw NFSError.notConnected }
        switch current {
        case .pureSwift(let key, let hasSubkey, let seq):
            self.engine = .pureSwift(contextKey: key, hasAcceptorSubkey: hasSubkey, nextGSSSeq: seq &+ 1)
            return try KerberosCrypto.makeMICToken(
                key: key,
                sentByAcceptor: false,
                acceptorSubkey: hasSubkey,
                sequenceNumber: seq,
                message: message
            )
        #if canImport(GSS)
        case .systemGSS(let box):
            return try box.getMIC(message)
        #endif
        }
    }

    private func verifyMIC(message: Data, micToken: Data) throws {
        guard let current = engine else { throw NFSError.notConnected }
        switch current {
        case .pureSwift(let key, let hasSubkey, _):
            try KerberosCrypto.verifyMICToken(
                key: key,
                expectFromAcceptor: true,
                acceptorSubkey: hasSubkey,
                message: message,
                micToken: micToken
            )
        #if canImport(GSS)
        case .systemGSS(let box):
            try box.verifyMIC(message: message, micToken: micToken)
        #endif
        }
    }

    private func wrapConfidential(plaintext: Data) throws -> Data {
        guard let current = engine else { throw NFSError.notConnected }
        switch current {
        case .pureSwift(let key, let hasSubkey, let seq):
            self.engine = .pureSwift(contextKey: key, hasAcceptorSubkey: hasSubkey, nextGSSSeq: seq &+ 1)
            return try KerberosCrypto.wrapConfidential(
                key: key,
                sentByAcceptor: false,
                acceptorSubkey: hasSubkey,
                sequenceNumber: seq,
                plaintext: plaintext
            )
        #if canImport(GSS)
        case .systemGSS(let box):
            return try box.wrapConfidential(plaintext)
        #endif
        }
    }

    private func unwrapConfidential(wrapToken: Data) throws -> Data {
        guard let current = engine else { throw NFSError.notConnected }
        switch current {
        case .pureSwift(let key, let hasSubkey, _):
            return try KerberosCrypto.unwrapConfidential(
                key: key,
                expectFromAcceptor: true,
                acceptorSubkey: hasSubkey,
                wrapToken: wrapToken
            )
        #if canImport(GSS)
        case .systemGSS(let box):
            return try box.unwrapConfidential(wrapToken)
        #endif
        }
    }

    #if canImport(GSS)
    private func establishSystemGSS(
        on rpc: NFSRPCConnection,
        nfsServerHost: String,
        principal: String?,
        program: UInt32,
        version: UInt32,
        timeout: TimeInterval
    ) async throws {
        let box = try SystemGSSBox(serviceHost: nfsServerHost, principal: principal)
        var incoming: Data?
        var currentHandle = Data()
        var gssProc = Self.procInit

        while true {
            let step = try box.step(incomingToken: incoming)
            let credBody = Self.encodeCredBody(
                gssProc: gssProc,
                seqNum: 0,
                service: serviceCode.rawValue,
                handle: currentHandle
            )
            var argWriter = XDRWriter(capacity: 8 + step.token.count)
            argWriter.writeOpaque(step.token)

            let rawReply = try await rpc.callRawAuth(
                program: program,
                version: version,
                procedure: 0,
                credFlavor: Self.authFlavor,
                credBody: credBody,
                verfFlavor: ONCRPCMessage.authNone,
                verfBody: Data(),
                arguments: argWriter.data,
                timeout: timeout
            )
            var r = XDRReader(data: rawReply.payload)
            currentHandle = try r.readOpaque(maxLength: 256)
            let major = try r.readUInt32()
            let minor = try r.readUInt32()
            let window = max(1, try r.readUInt32())
            let respTok = try r.readOpaque(maxLength: 65_536)

            if major == 0 {
                if !respTok.isEmpty && !step.isComplete {
                    _ = try box.step(incomingToken: respTok)
                }
                if rawReply.verifierFlavor == Self.authFlavor, !rawReply.verifierBody.isEmpty {
                    var winXDR = XDRWriter(capacity: 4)
                    winXDR.writeUInt32(window)
                    try box.verifyMIC(message: winXDR.data, micToken: rawReply.verifierBody)
                }
                self.contextHandle = currentHandle
                self.seqWindow = window
                self.maxInFlight = max(1, min(32, Int(window) / 2))
                self.nextRPCSeqNum = 1
                self.engine = .systemGSS(box)
                return
            } else if major == (1 << UInt32(GSS_C_SUPPLEMENTARY_OFFSET)) {
                incoming = respTok
                gssProc = Self.procContinueInit
            } else {
                throw NFSError.transportError("System GSS RPCSEC_GSS_INIT failed (major=\(major), minor=\(minor))", posixCode: EACCES)
            }
        }
    }
    #endif
}

#if canImport(GSS)
private final class SystemGSSBox: @unchecked Sendable {
    private static func canonicalOID(_ symbol: String) throws -> gss_OID {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let raw = symbol.withCString({ dlsym(rtldDefault, $0) }) else {
            throw NFSError.rpcFailure("Missing GSS OID symbol \(symbol)")
        }
        return raw.assumingMemoryBound(to: gss_OID_desc.self)
    }

    private var targetName: gss_name_t?
    private var credHandle: gss_cred_id_t?
    private var ctxHandle: gss_ctx_id_t?

    static func hasDefaultTicket() -> Bool {
        if let rawCC = getenv("KRB5CCNAME") {
            var minor: OM_uint32 = 0
            _ = gss_krb5_ccache_name(&minor, rawCC, nil)
        }
        guard let krb5OID = try? canonicalOID("__gss_krb5_mechanism_oid_desc") else { return false }
        var minor: OM_uint32 = 0
        var set: gss_OID_set?
        guard gss_create_empty_oid_set(&minor, &set) == GSS_S_COMPLETE, var oidSet = set else { return false }
        defer { gss_release_oid_set(&minor, &set) }
        guard gss_add_oid_set_member(&minor, krb5OID, &oidSet) == GSS_S_COMPLETE else { return false }
        var cred: gss_cred_id_t?
        let major = gss_acquire_cred(&minor, nil, 0, oidSet, GSS_C_INITIATE, &cred, nil, nil)
        if cred != nil { gss_release_cred(&minor, &cred) }
        return major == GSS_S_COMPLETE
    }

    init(serviceHost: String, principal: String?) throws {
        if let rawCC = getenv("KRB5CCNAME") {
            var minor: OM_uint32 = 0
            _ = gss_krb5_ccache_name(&minor, rawCC, nil)
        }
        let hostOID = try Self.canonicalOID("__gss_c_nt_hostbased_service_oid_desc")
        let targetStr = "nfs@\(serviceHost.lowercased())"
        self.targetName = try Self.importName(targetStr, oid: hostOID)

        let krb5OID = try Self.canonicalOID("__gss_krb5_mechanism_oid_desc")
        var minor: OM_uint32 = 0
        var set: gss_OID_set?
        guard gss_create_empty_oid_set(&minor, &set) == GSS_S_COMPLETE, var oidSet = set else {
            throw NFSError.transportError("Failed to allocate GSS OID set", posixCode: ENOMEM)
        }
        defer { gss_release_oid_set(&minor, &set) }
        _ = gss_add_oid_set_member(&minor, krb5OID, &oidSet)

        var userName: gss_name_t?
        if let principal, !principal.isEmpty {
            let pOID = try Self.canonicalOID("__gss_krb5_nt_principal_name_oid_desc")
            userName = try? Self.importName(principal, oid: pOID)
        }
        defer { if userName != nil { gss_release_name(&minor, &userName) } }

        var cred: gss_cred_id_t?
        let major = gss_acquire_cred(&minor, userName, 0, oidSet, GSS_C_INITIATE, &cred, nil, nil)
        guard major == GSS_S_COMPLETE, let cred else {
            if targetName != nil { gss_release_name(&minor, &targetName) }
            throw NFSError.transportError("No active Kerberos ticket in system credential cache", posixCode: EACCES)
        }
        self.credHandle = cred
    }

    deinit {
        var minor: OM_uint32 = 0
        if ctxHandle != nil { gss_delete_sec_context(&minor, &ctxHandle, nil) }
        if credHandle != nil { gss_release_cred(&minor, &credHandle) }
        if targetName != nil { gss_release_name(&minor, &targetName) }
    }

    func step(incomingToken: Data?) throws -> (token: Data, isComplete: Bool) {
        guard let target = targetName else { throw NFSError.notConnected }
        let krb5OID = try Self.canonicalOID("__gss_krb5_mechanism_oid_desc")
        let flags = OM_uint32(GSS_C_MUTUAL_FLAG | GSS_C_CONF_FLAG | GSS_C_INTEG_FLAG)
        var minor: OM_uint32 = 0
        var retFlags: OM_uint32 = 0
        var outDesc = gss_buffer_desc(length: 0, value: nil)
        defer { if outDesc.value != nil { gss_release_buffer(&minor, &outDesc) } }

        let major: OM_uint32
        if let incomingToken, !incomingToken.isEmpty {
            major = incomingToken.withUnsafeBytes { ptr in
                var inDesc = gss_buffer_desc(length: incomingToken.count, value: UnsafeMutableRawPointer(mutating: ptr.baseAddress))
                return gss_init_sec_context(&minor, credHandle, &ctxHandle, target, krb5OID, flags, 0, nil, &inDesc, nil, &outDesc, &retFlags, nil)
            }
        } else {
            var empty = gss_buffer_desc(length: 0, value: nil)
            major = gss_init_sec_context(&minor, credHandle, &ctxHandle, target, krb5OID, flags, 0, nil, &empty, nil, &outDesc, &retFlags, nil)
        }
        let contBit: OM_uint32 = 1 << OM_uint32(GSS_C_SUPPLEMENTARY_OFFSET)
        guard major == GSS_S_COMPLETE || major == contBit else {
            throw NFSError.transportError("GSS context initialization failed (\(major))", posixCode: EACCES)
        }
        let tok = (outDesc.length > 0 && outDesc.value != nil) ? Data(bytes: outDesc.value!, count: Int(outDesc.length)) : Data()
        return (tok, major == GSS_S_COMPLETE)
    }

    func getMIC(_ message: Data) throws -> Data {
        guard let ctx = ctxHandle else { throw NFSError.notConnected }
        var minor: OM_uint32 = 0
        var outDesc = gss_buffer_desc(length: 0, value: nil)
        defer { if outDesc.value != nil { gss_release_buffer(&minor, &outDesc) } }
        let major = message.withUnsafeBytes { ptr in
            var inDesc = gss_buffer_desc(length: message.count, value: UnsafeMutableRawPointer(mutating: ptr.baseAddress))
            return gss_get_mic(&minor, ctx, gss_qop_t(GSS_C_QOP_DEFAULT), &inDesc, &outDesc)
        }
        guard major == GSS_S_COMPLETE, outDesc.length > 0, let val = outDesc.value else {
            throw NFSError.rpcFailure("gss_get_mic failed (\(major))")
        }
        return Data(bytes: val, count: Int(outDesc.length))
    }

    func verifyMIC(message: Data, micToken: Data) throws {
        guard let ctx = ctxHandle else { throw NFSError.notConnected }
        var minor: OM_uint32 = 0
        var qop: gss_qop_t = 0
        let major = message.withUnsafeBytes { mPtr in
            micToken.withUnsafeBytes { tPtr in
                var mDesc = gss_buffer_desc(length: message.count, value: UnsafeMutableRawPointer(mutating: mPtr.baseAddress))
                var tDesc = gss_buffer_desc(length: micToken.count, value: UnsafeMutableRawPointer(mutating: tPtr.baseAddress))
                return gss_verify_mic(&minor, ctx, &mDesc, &tDesc, &qop)
            }
        }
        guard major == GSS_S_COMPLETE else {
            throw NFSError.rpcFailure("gss_verify_mic failed (\(major))")
        }
    }

    func wrapConfidential(_ plaintext: Data) throws -> Data {
        guard let ctx = ctxHandle else { throw NFSError.notConnected }
        var minor: OM_uint32 = 0
        var confState: Int32 = 0
        var outDesc = gss_buffer_desc(length: 0, value: nil)
        defer { if outDesc.value != nil { gss_release_buffer(&minor, &outDesc) } }
        let major = plaintext.withUnsafeBytes { ptr in
            var inDesc = gss_buffer_desc(length: plaintext.count, value: UnsafeMutableRawPointer(mutating: ptr.baseAddress))
            return gss_wrap(&minor, ctx, 1, gss_qop_t(GSS_C_QOP_DEFAULT), &inDesc, &confState, &outDesc)
        }
        guard major == GSS_S_COMPLETE, confState != 0, outDesc.length > 0, let val = outDesc.value else {
            throw NFSError.rpcFailure("gss_wrap failed (\(major))")
        }
        return Data(bytes: val, count: Int(outDesc.length))
    }

    func unwrapConfidential(_ wrapToken: Data) throws -> Data {
        guard let ctx = ctxHandle else { throw NFSError.notConnected }
        var minor: OM_uint32 = 0
        var confState: Int32 = 0
        var qop: gss_qop_t = 0
        var outDesc = gss_buffer_desc(length: 0, value: nil)
        defer { if outDesc.value != nil { gss_release_buffer(&minor, &outDesc) } }
        let major = wrapToken.withUnsafeBytes { ptr in
            var inDesc = gss_buffer_desc(length: wrapToken.count, value: UnsafeMutableRawPointer(mutating: ptr.baseAddress))
            return gss_unwrap(&minor, ctx, &inDesc, &outDesc, &confState, &qop)
        }
        guard major == GSS_S_COMPLETE, outDesc.value != nil || outDesc.length == 0 else {
            throw NFSError.rpcFailure("gss_unwrap failed (\(major))")
        }
        return outDesc.length > 0 ? Data(bytes: outDesc.value!, count: Int(outDesc.length)) : Data()
    }

    private static func importName(_ str: String, oid: gss_OID) throws -> gss_name_t {
        let utf8 = Data(str.utf8)
        var minor: OM_uint32 = 0
        var out: gss_name_t?
        let major = utf8.withUnsafeBytes { ptr in
            var desc = gss_buffer_desc(length: utf8.count, value: UnsafeMutableRawPointer(mutating: ptr.baseAddress))
            return gss_import_name(&minor, &desc, oid, &out)
        }
        guard major == GSS_S_COMPLETE, let out else {
            throw NFSError.invalidConfiguration("Failed to import GSS name \(str)")
        }
        return out
    }
}
#endif
