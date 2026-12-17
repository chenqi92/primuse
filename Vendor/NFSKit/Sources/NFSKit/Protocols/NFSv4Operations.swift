import Darwin
import Foundation

/// RFC 7530 (NFSv4.0) & RFC 8881 (NFSv4.1) stateful COMPOUND client over a single TCP port (default 2049).
actor NFSv4Session {
    static let program: UInt32 = 100_003
    static let version: UInt32 = 4
    static let defaultPort: UInt16 = 2049
    static let procCompound: UInt32 = 1

    // NFSv4 operation opcodes
    static let opAccess: UInt32             = 3
    static let opClose: UInt32              = 4
    static let opCreate: UInt32             = 6
    static let opGetattr: UInt32            = 9
    static let opGetfh: UInt32              = 10
    static let opLookup: UInt32             = 15
    static let opOpen: UInt32               = 18
    static let opOpenConfirm: UInt32        = 20
    static let opPutfh: UInt32              = 22
    static let opPutrootfh: UInt32          = 24
    static let opRead: UInt32               = 25
    static let opReaddir: UInt32            = 26
    static let opRemove: UInt32             = 28
    static let opRename: UInt32             = 29
    static let opRenew: UInt32              = 30
    static let opRestorefh: UInt32          = 31
    static let opSavefh: UInt32             = 32
    static let opSecinfo: UInt32            = 33
    static let opSetattr: UInt32            = 34
    static let opSetclientid: UInt32        = 35
    static let opSetclientidConfirm: UInt32 = 36
    static let opWrite: UInt32              = 38
    static let opExchangeID: UInt32         = 42
    static let opCreateSession: UInt32      = 43
    static let opDestroySession: UInt32     = 44
    static let opSecinfoNoName: UInt32      = 52
    static let opSequence: UInt32           = 53
    static let opDestroyClientID: UInt32    = 57
    static let opReclaimComplete: UInt32    = 58

    // Attribute bit masks: word0 = TYPE(1), SIZE(4), RDATTR_ERROR(11), FILEHANDLE(19), FILEID(20)
    //                      word1 = MODE(33->1), TIME_METADATA(52->20), TIME_MODIFY(53->21)
    static let attrWord0Stat: UInt32    = (1 << 1) | (1 << 4) | (1 << 20)
    static let attrWord0Readdir: UInt32 = (1 << 1) | (1 << 4) | (1 << 11) | (1 << 19) | (1 << 20)
    static let attrWord1Common: UInt32  = (1 << 1) | (1 << 20) | (1 << 21)

    struct StateID4: Sendable {
        let seqid: UInt32
        let other: Data // 12 fixed bytes
    }

    struct OpenOwnerLease: Sendable {
        let ownerBytes: Data
        var nextSeqID: UInt32

        mutating func takeSeqID() -> UInt32 {
            defer { nextSeqID &+= 1 }
            return nextSeqID
        }
    }

    private struct SlotState {
        let slotID: UInt32
        var seqID: UInt32
    }

    let rpc: NFSRPCConnection
    let auth: RPCUnixAuth
    let timeout: TimeInterval

    private(set) var minorVersion: UInt32 = 1
    private(set) var clientID: UInt64 = 0
    private(set) var sessionID: Data? // 16 bytes for v4.1
    private(set) var exportFH: Data?
    private(set) var maxReadBytes: Int = 524_288
    private(set) var maxWriteBytes: Int = 524_288

    private var freeSlots: [SlotState] = []
    private var slotWaiters: [CheckedContinuation<SlotState, Never>] = []
    private var totalSlots: UInt32 = 1
    private let openOwnerPrefix = "nfskit-oo-\(UUID().uuidString.prefix(12))"
    private var nextOpenOwnerIndex: UInt64 = 1
    private var freeOpenOwners: [OpenOwnerLease] = []
    private let bootVerifier: Data = {
        var w = XDRWriter(capacity: 8)
        w.writeUInt64(UInt64(Date().timeIntervalSince1970 * 1_000))
        return w.data
    }()

    init(rpc: NFSRPCConnection, auth: RPCUnixAuth, timeout: TimeInterval) {
        self.rpc = rpc
        self.auth = auth
        self.timeout = timeout
    }

    func mount(exportPath: String) async throws {
        try await rpc.connect()
        try await establishSession()

        let comps = exportPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        let fh = try await lookupFromRoot(components: comps)
        self.exportFH = fh
    }

    func close() async {
        if let sid = sessionID, minorVersion == 1 {
            var w = XDRWriter(capacity: 32)
            w.writeUInt32(Self.opDestroySession)
            w.writeFixedOpaque(sid)
            _ = try? await rawCompound(minor: 1, opCount: 1, opsData: w.data, operation: "destroy_session")
            if clientID != 0 {
                var cw = XDRWriter(capacity: 24)
                cw.writeUInt32(Self.opDestroyClientID)
                cw.writeUInt64(clientID)
                _ = try? await rawCompound(minor: 1, opCount: 1, opsData: cw.data, operation: "destroy_clientid")
            }
        }
        if let gss = await rpc.activeGSSSession {
            await gss.destroy(on: rpc, program: Self.program, version: Self.version, timeout: min(3, timeout))
        }
        sessionID = nil
        exportFH = nil
        await rpc.close()
    }

    /// Queries RFC 7530 §16.31 `SECINFO` (or RFC 8881 §18.45 `SECINFO_NO_NAME` for `/`) to discover server-preferred Kerberos flavors.
    func querySecinfoKerberosFlavors(exportPath: String) async throws -> [NFSKerberosSecurity] {
        try await rpc.connect()
        try await establishSession()

        let comps = exportPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)

        var w = XDRWriter(capacity: 128)
        w.writeUInt32(Self.opPutrootfh)
        let opCount: UInt32
        let expectOp: UInt32

        if let last = comps.last {
            for parent in comps.dropLast() {
                w.writeUInt32(Self.opLookup)
                w.writeString(parent)
            }
            w.writeUInt32(Self.opSecinfo)
            w.writeString(last)
            opCount = UInt32(2 + comps.count - 1)
            expectOp = Self.opSecinfo
        } else if minorVersion == 1 {
            w.writeUInt32(Self.opSecinfoNoName)
            w.writeUInt32(0) // SECINFO_STYLE4_CURRENT_FH
            opCount = 2
            expectOp = Self.opSecinfoNoName
        } else {
            return []
        }

        var r = try await compound(opCount: opCount, opsData: w.data, operation: "secinfo")
        try expectOpResult(&r, expectedOp: Self.opPutrootfh, operation: "putrootfh")
        if !comps.isEmpty {
            for _ in comps.dropLast() {
                try expectOpResult(&r, expectedOp: Self.opLookup, operation: "lookup")
            }
        }
        try expectOpResult(&r, expectedOp: expectOp, operation: "secinfo")

        let entryCount = try r.readUInt32()
        let rawKrb5OID = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x12, 0x01, 0x02, 0x02])
        var flavors: [NFSKerberosSecurity] = []
        for _ in 0..<min(entryCount, 16) {
            let flavor = try r.readUInt32()
            if flavor == RPCSECGSSSession.authFlavor {
                let oid = try r.readOpaque(maxLength: 128)
                _ = try r.readUInt32() // qop
                let svc = try r.readUInt32()
                if oid == rawKrb5OID || oid == KerberosASN1.krb5MechOIDTLV {
                    switch svc {
                    case 1 where !flavors.contains(.krb5):  flavors.append(.krb5)
                    case 2 where !flavors.contains(.krb5i): flavors.append(.krb5i)
                    case 3 where !flavors.contains(.krb5p): flavors.append(.krb5p)
                    default: break
                    }
                }
            } else if let mapped = RPCSECGSSSession.security(forPseudoFlavor: flavor), !flavors.contains(mapped) {
                flavors.append(mapped)
            }
        }
        return flavors
    }

    // MARK: - Handshake (NFSv4.1 with automatic fallback to NFSv4.0)

    private func establishSession() async throws {
        if sessionID != nil || (minorVersion == 0 && clientID != 0) {
            return
        }
        do {
            try await handshakeV41()
            minorVersion = 1
        } catch let NFSError.nfs4Status(code, _) where code == 10021 || code == 10004 {
            // NFS4ERR_MINOR_VERS_MISMATCH (10021) -> fallback to NFSv4.0
            try await handshakeV40()
            minorVersion = 0
        }
    }

    private func handshakeV41() async throws {
        let owner = Data("nfskit-v41-\(UUID().uuidString)".utf8)
        var ex = XDRWriter(capacity: 128)
        ex.writeUInt32(Self.opExchangeID)
        ex.writeFixedOpaque(bootVerifier)
        ex.writeOpaque(owner)
        ex.writeUInt32(0) // eia_flags
        ex.writeUInt32(0) // SP4_NONE
        ex.writeUInt32(0) // eia_client_impl_id<1> = empty

        var exReader = try await rawCompound(minor: 1, opCount: 1, opsData: ex.data, operation: "exchange_id")
        try expectOpResult(&exReader, expectedOp: Self.opExchangeID, operation: "exchange_id")
        let cid = try exReader.readUInt64()
        let seq = try exReader.readUInt32()

        var cs = XDRWriter(capacity: 192)
        cs.writeUInt32(Self.opCreateSession)
        cs.writeUInt64(cid)
        cs.writeUInt32(seq)
        cs.writeUInt32(0) // csa_flags
        // Fore channel attrs
        cs.writeUInt32(0)         // headerpadsize
        cs.writeUInt32(1_056_768) // maxrequestsize
        cs.writeUInt32(1_056_768) // maxresponsesize
        cs.writeUInt32(8_192)     // maxresponsesize_cached
        cs.writeUInt32(16)        // maxoperations
        cs.writeUInt32(8)         // maxrequests (slots)
        cs.writeUInt32(0)         // rdma_ird<1>
        // Back channel attrs
        cs.writeUInt32(0)
        cs.writeUInt32(4_096)
        cs.writeUInt32(4_096)
        cs.writeUInt32(0)
        cs.writeUInt32(2)
        cs.writeUInt32(1)
        cs.writeUInt32(0)
        // cb_program + sec_parms (AUTH_NONE)
        cs.writeUInt32(0x4000_0000)
        cs.writeUInt32(1)
        cs.writeUInt32(0) // AUTH_NONE

        var csReader = try await rawCompound(minor: 1, opCount: 1, opsData: cs.data, operation: "create_session")
        try expectOpResult(&csReader, expectedOp: Self.opCreateSession, operation: "create_session")
        let sid = try csReader.readFixedOpaque(count: 16)
        _ = try csReader.readUInt32() // csr_sequence
        _ = try csReader.readUInt32() // csr_flags
        // Fore channel attrs negotiated by server
        _ = try csReader.readUInt32() // pad
        let negotiatedReq = Int(clamping: try csReader.readUInt32())
        let negotiatedResp = Int(clamping: try csReader.readUInt32())
        _ = try csReader.readUInt32() // cached
        _ = try csReader.readUInt32() // maxops
        let negotiatedSlots = max(1, min(8, UInt32(clamping: try csReader.readUInt32())))

        self.clientID = cid
        self.sessionID = sid
        self.totalSlots = negotiatedSlots
        self.freeSlots = (0..<negotiatedSlots).map { SlotState(slotID: $0, seqID: 1) }
        if negotiatedReq > 16_384 {
            self.maxWriteBytes = min(1_048_576, negotiatedReq - 4_096)
        }
        if negotiatedResp > 16_384 {
            self.maxReadBytes = min(1_048_576, negotiatedResp - 4_096)
        }

        // RECLAIM_COMPLETE (rca_one_fs = FALSE)
        var rc = XDRWriter(capacity: 16)
        rc.writeUInt32(Self.opReclaimComplete)
        rc.writeBool(false)
        _ = try? await compound(opCount: 1, opsData: rc.data, operation: "reclaim_complete")
    }

    private func handshakeV40() async throws {
        let owner = Data("nfskit-v40-\(UUID().uuidString)".utf8)
        var sc = XDRWriter(capacity: 160)
        sc.writeUInt32(Self.opSetclientid)
        sc.writeFixedOpaque(bootVerifier)
        sc.writeOpaque(owner)
        sc.writeUInt32(0) // cb_program
        sc.writeString("tcp")
        sc.writeString("0.0.0.0.0.0")
        sc.writeUInt32(0) // callback_ident

        var scReader = try await rawCompound(minor: 0, opCount: 1, opsData: sc.data, operation: "setclientid")
        try expectOpResult(&scReader, expectedOp: Self.opSetclientid, operation: "setclientid")
        let cid = try scReader.readUInt64()
        let verifier = try scReader.readFixedOpaque(count: 8)

        var cfm = XDRWriter(capacity: 32)
        cfm.writeUInt32(Self.opSetclientidConfirm)
        cfm.writeUInt64(cid)
        cfm.writeFixedOpaque(verifier)
        var cfmReader = try await rawCompound(minor: 0, opCount: 1, opsData: cfm.data, operation: "setclientid_confirm")
        try expectOpResult(&cfmReader, expectedOp: Self.opSetclientidConfirm, operation: "setclientid_confirm")
        self.clientID = cid
    }

    // MARK: - COMPOUND Execution & Slot Accounting

    func compound(opCount: UInt32, opsData: Data, operation: String) async throws -> XDRReader {
        if minorVersion == 1, let sid = sessionID {
            var slot = await acquireSlot()
            var seq = XDRWriter(capacity: 48 + opsData.count)
            seq.writeUInt32(Self.opSequence)
            seq.writeFixedOpaque(sid)
            seq.writeUInt32(slot.seqID)
            seq.writeUInt32(slot.slotID)
            seq.writeUInt32(max(slot.slotID, totalSlots - 1))
            seq.writeBool(false) // sa_cachethis
            seq.writeRawBytes(opsData)

            do {
                var r = try await rawCompound(
                    minor: 1,
                    opCount: opCount + 1,
                    opsData: seq.data,
                    operation: operation,
                    allowOverallError: true
                )
                let resOp = try r.readUInt32()
                let seqStatus = try r.readUInt32()
                guard resOp == Self.opSequence else {
                    releaseSlot(slot)
                    throw NFSError.malformedPacket("Expected OP_SEQUENCE reply, got \(resOp)")
                }
                if seqStatus == 0 {
                    slot.seqID &+= 1
                    _ = try r.readFixedOpaque(count: 16) // sr_sessionid
                    _ = try r.readUInt32() // sr_sequenceid
                    _ = try r.readUInt32() // sr_slotid
                    _ = try r.readUInt32() // sr_highest_slotid
                    _ = try r.readUInt32() // sr_target_highest_slotid
                    _ = try r.readUInt32() // sr_status_flags
                    releaseSlot(slot)
                    return r
                } else {
                    releaseSlot(slot)
                    throw NFSError.nfs4Status(seqStatus, operation: "sequence(\(operation))")
                }
            } catch {
                releaseSlot(slot)
                throw error
            }
        } else {
            return try await rawCompound(
                minor: 0,
                opCount: opCount,
                opsData: opsData,
                operation: operation,
                allowOverallError: true
            )
        }
    }

    private func rawCompound(
        minor: UInt32,
        opCount: UInt32,
        opsData: Data,
        operation: String,
        allowOverallError: Bool = false
    ) async throws -> XDRReader {
        var req = XDRWriter(capacity: 32 + opsData.count)
        req.writeString("") // tag
        req.writeUInt32(minor)
        req.writeUInt32(opCount)
        req.writeRawBytes(opsData)

        let reply = try await rpc.call(
            program: Self.program,
            version: Self.version,
            procedure: Self.procCompound,
            auth: auth,
            arguments: req.data,
            timeout: timeout
        )
        var r = XDRReader(data: reply)
        let overallStatus = try r.readUInt32()
        _ = try r.readString(maxLength: 256) // tag
        let resCount = try r.readUInt32()
        if overallStatus != 0, (!allowOverallError || resCount == 0) {
            throw NFSError.nfs4Status(overallStatus, operation: operation)
        }
        return r
    }

    private func acquireSlot() async -> SlotState {
        if !freeSlots.isEmpty {
            return freeSlots.removeFirst()
        }
        return await withCheckedContinuation { cont in
            slotWaiters.append(cont)
        }
    }

    private func releaseSlot(_ slot: SlotState) {
        if !slotWaiters.isEmpty {
            let waiter = slotWaiters.removeFirst()
            waiter.resume(returning: slot)
        } else {
            freeSlots.append(slot)
        }
    }

    func expectOpResult(_ r: inout XDRReader, expectedOp: UInt32, operation: String) throws {
        let op = try r.readUInt32()
        guard op == expectedOp else {
            throw NFSError.malformedPacket("NFSv4 expected op \(expectedOp) in \(operation), got \(op)")
        }
        let status = try r.readUInt32()
        guard status == 0 else {
            throw NFSError.nfs4Status(status, operation: operation)
        }
    }

    func checkoutOpenOwner() -> OpenOwnerLease {
        if let existing = freeOpenOwners.popLast() {
            return existing
        }
        let idx = nextOpenOwnerIndex
        nextOpenOwnerIndex &+= 1
        return OpenOwnerLease(
            ownerBytes: Data("\(openOwnerPrefix)-\(idx)".utf8),
            nextSeqID: 1
        )
    }

    func checkinOpenOwner(_ lease: OpenOwnerLease) {
        if freeOpenOwners.count < 32 {
            freeOpenOwners.append(lease)
        }
    }

    // MARK: - Path Lookup & Attributes

    func requireExportFH() throws -> Data {
        guard let exportFH else { throw NFSError.notConnected }
        return exportFH
    }

    private func lookupFromRoot(components: [String]) async throws -> Data {
        var w = XDRWriter(capacity: 128)
        w.writeUInt32(Self.opPutrootfh)
        for comp in components {
            w.writeUInt32(Self.opLookup)
            w.writeString(comp)
        }
        w.writeUInt32(Self.opGetfh)

        var r = try await compound(
            opCount: UInt32(2 + components.count),
            opsData: w.data,
            operation: "mount_lookup"
        )
        try expectOpResult(&r, expectedOp: Self.opPutrootfh, operation: "putrootfh")
        for _ in components {
            try expectOpResult(&r, expectedOp: Self.opLookup, operation: "lookup")
        }
        try expectOpResult(&r, expectedOp: Self.opGetfh, operation: "getfh")
        return try r.readOpaque(maxLength: 128)
    }

    func resolveFH(relativePath: String) async throws -> (fh: Data, attrs: NFSFileAttributes) {
        let baseFH = try requireExportFH()
        let comps = relativePath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)

        var w = XDRWriter(capacity: 160)
        w.writeUInt32(Self.opPutfh)
        w.writeOpaque(baseFH)
        for comp in comps {
            w.writeUInt32(Self.opLookup)
            w.writeString(comp)
        }
        w.writeUInt32(Self.opGetfh)
        w.writeUInt32(Self.opGetattr)
        w.writeUInt32Array([Self.attrWord0Stat, Self.attrWord1Common])

        var r = try await compound(
            opCount: UInt32(3 + comps.count),
            opsData: w.data,
            operation: "lookup"
        )
        try expectOpResult(&r, expectedOp: Self.opPutfh, operation: "putfh")
        for _ in comps {
            try expectOpResult(&r, expectedOp: Self.opLookup, operation: "lookup")
        }
        try expectOpResult(&r, expectedOp: Self.opGetfh, operation: "getfh")
        let fh = try r.readOpaque(maxLength: 128)
        try expectOpResult(&r, expectedOp: Self.opGetattr, operation: "getattr")
        let decoded = try Self.decodeFattr4(&r)
        return (fh, decoded.attributes)
    }

    func getattr(fh: Data) async throws -> NFSFileAttributes {
        var w = XDRWriter(capacity: 96)
        w.writeUInt32(Self.opPutfh)
        w.writeOpaque(fh)
        w.writeUInt32(Self.opGetattr)
        w.writeUInt32Array([Self.attrWord0Stat, Self.attrWord1Common])

        var r = try await compound(opCount: 2, opsData: w.data, operation: "getattr")
        try expectOpResult(&r, expectedOp: Self.opPutfh, operation: "putfh")
        try expectOpResult(&r, expectedOp: Self.opGetattr, operation: "getattr")
        return try Self.decodeFattr4(&r).attributes
    }

    struct DecodedFattr4: Sendable {
        let attributes: NFSFileAttributes
        let fileHandle: Data?
        let rdAttrError: UInt32?
    }

    static func decodeFattr4(_ r: inout XDRReader) throws -> DecodedFattr4 {
        let mask = try r.readUInt32Array(maxElements: 16)
        let attrBytes = try r.readOpaque(maxLength: 262_144)
        var sub = XDRReader(data: attrBytes)

        let w0 = mask.count > 0 ? mask[0] : 0
        let w1 = mask.count > 1 ? mask[1] : 0

        var type: NFSFileType = .unknown
        var size: UInt64 = 0
        var rdErr: UInt32?
        var fh: Data?
        var fileID: UInt64 = 0
        var mode: UInt32 = 0
        var ctimeSec = 0
        var ctimeNsec: UInt32 = 0
        var mtimeSec = 0
        var mtimeNsec: UInt32 = 0

        if (w0 & (1 << 1)) != 0 {
            type = NFSFileType(rawValue: try sub.readUInt32()) ?? .unknown
        }
        if (w0 & (1 << 4)) != 0 {
            size = try sub.readUInt64()
        }
        if (w0 & (1 << 11)) != 0 {
            rdErr = try sub.readUInt32()
        }
        if (w0 & (1 << 19)) != 0 {
            fh = try sub.readOpaque(maxLength: 128)
        }
        if (w0 & (1 << 20)) != 0 {
            fileID = try sub.readUInt64()
        }
        if (w1 & (1 << 1)) != 0 {
            mode = try sub.readUInt32()
        }
        if (w1 & (1 << 20)) != 0 {
            ctimeSec = Int(clamping: try sub.readInt64())
            ctimeNsec = try sub.readUInt32()
        }
        if (w1 & (1 << 21)) != 0 {
            mtimeSec = Int(clamping: try sub.readInt64())
            mtimeNsec = try sub.readUInt32()
        }

        return DecodedFattr4(
            attributes: NFSFileAttributes(
                type: type,
                mode: mode,
                uid: 0,
                gid: 0,
                size: size,
                fileID: fileID,
                mtimeSeconds: mtimeSec,
                mtimeNanoseconds: mtimeNsec,
                ctimeSeconds: ctimeSec,
                ctimeNanoseconds: ctimeNsec
            ),
            fileHandle: fh,
            rdAttrError: rdErr
        )
    }
}
