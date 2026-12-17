import Foundation

/// Pure-Swift DCE/RPC `SRVSVC` (`NetrShareEnum` Opnum 15, Level 1) share enumerator over `IPC$\srvsvc` ([MS-SRVS] 3.1.4.8).
enum SMBSRVSVCShareEnumerator {
    // SRVSVC UUID 4b324fc8-1670-01d3-1278-5a47bf6ee188 v3.0 (Little-Endian DCE GUID wire encoding)
    private static let srvsvcUUIDLE: [UInt8] = [
        0xC8, 0x4F, 0x32, 0x4B, 0x70, 0x16, 0xD3, 0x01,
        0x12, 0x78, 0x5A, 0x47, 0xBF, 0x6E, 0xE1, 0x88,
        0x03, 0x00, 0x00, 0x00
    ]
    // NDR 32-bit Transfer Syntax UUID 8a885d04-1ceb-11c9-9fe8-08002b104860 v2.0
    private static let ndr32UUIDLE: [UInt8] = [
        0x04, 0x5D, 0x88, 0x8A, 0xEB, 0x1C, 0xC9, 0x11,
        0x9F, 0xE8, 0x08, 0x00, 0x2B, 0x10, 0x48, 0x60,
        0x02, 0x00, 0x00, 0x00
    ]

    private static let fsctlPipeTransceive: UInt32 = 0x0011_C017

    static func listShares(on connection: SMBConnection, serverHost: String) async throws -> [SMBShareInfo] {
        let tree = try await connection.treeConnect(shareName: "IPC$")
        defer {
            Task { try? await connection.treeDisconnect(treeID: tree.treeID) }
        }

        // Open named pipe "srvsvc" inside IPC$
        let createBody = SMBTreeOperations.buildCreateBody(
            path: "srvsvc",
            desiredAccess: SMBTreeOperations.fileReadData | SMBTreeOperations.fileWriteData | SMBTreeOperations.fileReadAttributes | SMBTreeOperations.synchronize,
            fileAttributes: 0,
            shareAccess: SMBTreeOperations.shareAll,
            disposition: SMBTreeOperations.open,
            createOptions: 0
        )
        let createResp = try await connection.sendSingle(
            SMBPendingRequestSpec(command: .create, treeID: tree.treeID, body: createBody, expectedMaxResponsePayload: 512)
        )
        guard createResp.header.status.isSuccess else {
            throw SMBError.serverStatus(createResp.header.status, command: .create)
        }
        let pipeFileID = try SMBTreeOperations.parseCreateResponse(createResp.rawPDU).fileID
        defer {
            let closeBody = SMBTreeOperations.buildCloseBody(fileID: pipeFileID)
            Task {
                _ = try? await connection.sendSingle(
                    SMBPendingRequestSpec(command: .close, treeID: tree.treeID, body: closeBody, expectedMaxResponsePayload: 128)
                )
            }
        }

        // 1. DCE/RPC Bind (ptype = 11)
        let bindPDU = buildRPCBindPDU()
        let bindReply = try await pipeTransceive(connection: connection, treeID: tree.treeID, fileID: pipeFileID, input: bindPDU)
        guard bindReply.count >= 24, bindReply[2] == 12 else { // ptype 12 = bind_ack
            throw SMBError.protocolViolation("SRVSVC RPC bind rejected")
        }

        // 2. DCE/RPC Request: NetrShareEnum (Opnum 15, Level 1)
        let reqPDU = buildNetrShareEnumRequest(serverHost: serverHost)
        let rpcPayload = try await pipeTransceiveReassembled(
            connection: connection,
            treeID: tree.treeID,
            fileID: pipeFileID,
            input: reqPDU
        )
        return try parseNetrShareEnumStub(rpcPayload)
    }

    private static func pipeTransceive(
        connection: SMBConnection,
        treeID: UInt32,
        fileID: SMBFileID,
        input: Data
    ) async throws -> Data {
        let ioctlBody = SMBTreeOperations.buildIOCTLBody(
            ctlCode: fsctlPipeTransceive,
            fileID: fileID,
            input: input,
            maxOutputResponse: 65_536,
            isFSCTL: true
        )
        let resp = try await connection.sendSingle(
            SMBPendingRequestSpec(command: .ioctl, treeID: treeID, body: ioctlBody, expectedMaxResponsePayload: 65_536)
        )
        if resp.header.status == .bufferOverflow {
            // Partial transceive response; caller may read remaining bytes via SMB2_READ
            return try SMBTreeOperations.parseIOCTLResponse(resp.rawPDU)
        }
        guard resp.header.status.isSuccess else {
            throw SMBError.serverStatus(resp.header.status, command: .ioctl)
        }
        return try SMBTreeOperations.parseIOCTLResponse(resp.rawPDU)
    }

    /// Reassembles multi-fragment DCE/RPC Response PDUs (`PFC_FIRST_FRAG` / `PFC_LAST_FRAG`) into contiguous stub data.
    private static func pipeTransceiveReassembled(
        connection: SMBConnection,
        treeID: UInt32,
        fileID: SMBFileID,
        input: Data
    ) async throws -> Data {
        var raw = try await pipeTransceive(connection: connection, treeID: treeID, fileID: fileID, input: input)
        var stub = Data()

        while true {
            // Ensure we have full current RPC fragment (frag_length at offset 8..10)
            while raw.count < 16 {
                let more = try await readPipe(connection: connection, treeID: treeID, fileID: fileID)
                guard !more.isEmpty else { break }
                raw.append(more)
            }
            guard raw.count >= 24 else {
                throw SMBError.malformedPacket("Truncated DCE/RPC response header (\(raw.count) bytes)")
            }
            var hr = BinaryReader(raw)
            _ = try hr.readUInt8() // rpc_vers = 5
            _ = try hr.readUInt8() // rpc_vers_minor = 0
            let ptype = try hr.readUInt8()
            let pfcFlags = try hr.readUInt8()
            _ = try hr.readUInt32LE() // packed_drep
            let fragLen = Int(try hr.readUInt16LE())
            let authLen = Int(try hr.readUInt16LE())

            guard ptype == 2 else { // 2 = response
                throw SMBError.protocolViolation("Expected DCE/RPC response ptype 2, got \(ptype)")
            }
            while raw.count < fragLen {
                let more = try await readPipe(connection: connection, treeID: treeID, fileID: fileID)
                guard !more.isEmpty else { break }
                raw.append(more)
            }
            guard raw.count >= fragLen, fragLen >= 24 + authLen else {
                throw SMBError.malformedPacket("Incomplete DCE/RPC fragment")
            }
            let stubEnd = fragLen - (authLen > 0 ? (authLen + 8) : 0)
            if stubEnd > 24 {
                stub.append(raw[(raw.startIndex + 24)..<(raw.startIndex + stubEnd)])
            }
            raw.removeSubrange(raw.startIndex..<(raw.startIndex + fragLen))

            if (pfcFlags & 0x02) != 0 { // PFC_LAST_FRAG
                break
            }
        }
        return stub
    }

    private static func readPipe(connection: SMBConnection, treeID: UInt32, fileID: SMBFileID) async throws -> Data {
        let body = SMBTreeOperations.buildReadBody(fileID: fileID, offset: 0, length: 65_536)
        let resp = try await connection.sendSingle(
            SMBPendingRequestSpec(command: .read, treeID: treeID, body: body, expectedMaxResponsePayload: 65_536)
        )
        guard resp.header.status.isSuccess else { return Data() }
        return try SMBTreeOperations.parseReadResponse(resp.rawPDU)
    }

    private static func buildRPCBindPDU() -> Data {
        var w = BinaryWriter(capacity: 72)
        w.writeUInt8(5)    // rpc_vers
        w.writeUInt8(0)    // rpc_vers_minor
        w.writeUInt8(11)   // ptype = bind
        w.writeUInt8(0x03) // PFC_FIRST_FRAG | PFC_LAST_FRAG
        w.writeBytes([0x10, 0x00, 0x00, 0x00]) // Little-Endian NDR data representation
        w.writeUInt16LE(72) // frag_length = 72
        w.writeUInt16LE(0)  // auth_length = 0
        w.writeUInt32LE(1)  // call_id = 1
        w.writeUInt16LE(4280) // max_xmit_frag
        w.writeUInt16LE(4280) // max_recv_frag
        w.writeUInt32LE(0)  // assoc_group_id
        w.writeUInt8(1)     // n_context_elem = 1
        w.writeZeros(3)     // reserved
        w.writeUInt16LE(0)  // p_cont_id = 0
        w.writeUInt8(1)     // n_transfer_syn = 1
        w.writeUInt8(0)     // reserved
        w.writeBytes(srvsvcUUIDLE)
        w.writeBytes(ndr32UUIDLE)
        return w.data
    }

    private static func buildNetrShareEnumRequest(serverHost: String) -> Data {
        var stub = BinaryWriter(capacity: 128)
        let cleanHost = NTLMAuthenticator.sanitizeTargetHost(serverHost)
        let unc = "\\\\\(cleanHost.isEmpty ? serverHost : cleanHost)\0"
        let uncUTF16 = unc.data(using: .utf16LittleEndian) ?? Data([0, 0])
        let charCount = UInt32(uncUTF16.count / 2)

        // ServerUnc [unique] wchar_t*
        stub.writeUInt32LE(0x0002_0000) // Referent ID
        stub.writeUInt32LE(charCount)   // MaxCount
        stub.writeUInt32LE(0)           // Offset
        stub.writeUInt32LE(charCount)   // ActualCount
        stub.writeBytes(uncUTF16)
        stub.align(to: 4)

        // InfoStruct: SHARE_ENUM_STRUCT (Level = 1, SwitchValue = 1, SHARE_INFO_1_CONTAINER* -> EntriesRead=0, Buffer=NULL)
        stub.writeUInt32LE(1)           // Level = 1
        stub.writeUInt32LE(1)           // Union arm = 1
        stub.writeUInt32LE(0x0002_0004) // Container pointer referent ID
        stub.writeUInt32LE(0)           // EntriesRead = 0
        stub.writeUInt32LE(0)           // Buffer pointer = NULL

        // PreferedMaximumLength = 0xFFFFFFFF
        stub.writeUInt32LE(0xFFFF_FFFF)
        // ResumeHandle [unique] DWORD* = NULL
        stub.writeUInt32LE(0)

        let fragLen = UInt16(24 + stub.count)
        var rpc = BinaryWriter(capacity: Int(fragLen))
        rpc.writeUInt8(5)
        rpc.writeUInt8(0)
        rpc.writeUInt8(0)    // ptype = request
        rpc.writeUInt8(0x03) // first + last
        rpc.writeBytes([0x10, 0x00, 0x00, 0x00])
        rpc.writeUInt16LE(fragLen)
        rpc.writeUInt16LE(0)
        rpc.writeUInt32LE(2) // call_id = 2
        rpc.writeUInt32LE(UInt32(stub.count)) // alloc_hint
        rpc.writeUInt16LE(0) // p_cont_id = 0
        rpc.writeUInt16LE(15) // opnum = 15 (NetrShareEnum)
        rpc.writeBytes(stub.data)
        return rpc.data
    }

    private static func parseNetrShareEnumStub(_ stub: Data) throws -> [SMBShareInfo] {
        var r = BinaryReader(stub)
        let level = try r.readUInt32LE()
        _ = try r.readUInt32LE() // Union switch
        let containerPtr = try r.readUInt32LE()
        guard level == 1, containerPtr != 0 else { return [] }

        let entriesRead = Int(try r.readUInt32LE())
        let arrayPtr = try r.readUInt32LE()
        guard entriesRead > 0, arrayPtr != 0 else { return [] }

        let maxCount = Int(try r.readUInt32LE())
        let count = min(entriesRead, maxCount)

        struct RawEntry {
            let namePtr: UInt32
            let rawType: UInt32
            let remarkPtr: UInt32
        }
        var headers: [RawEntry] = []
        headers.reserveCapacity(count)
        for _ in 0..<count {
            let np = try r.readUInt32LE()
            let tp = try r.readUInt32LE()
            let rp = try r.readUInt32LE()
            headers.append(RawEntry(namePtr: np, rawType: tp, remarkPtr: rp))
        }

        func readNDRString() throws -> String {
            // Align to 4 bytes
            let rem = r.offset % 4
            if rem != 0 { try r.skip(4 - rem) }
            _ = try r.readUInt32LE() // MaxCount
            _ = try r.readUInt32LE() // Offset
            let actualChars = Int(try r.readUInt32LE())
            let str = try r.readUTF16LEString(byteCount: actualChars * 2)
            let padRem = r.offset % 4
            if padRem != 0 && r.remainingCount >= (4 - padRem) {
                try r.skip(4 - padRem)
            }
            return str
        }

        var shares: [SMBShareInfo] = []
        shares.reserveCapacity(count)
        for h in headers {
            let name = h.namePtr != 0 ? (try readNDRString()) : ""
            let comment = h.remarkPtr != 0 ? (try readNDRString()) : ""
            let baseType = h.rawType & 0x0000_FFFF
            let isSpecial = (h.rawType & 0x8000_0000) != 0 || name.hasSuffix("$")
            let kind = SMBShareInfo.ShareKind(rawValue: baseType) ?? .unknown
            if !name.isEmpty {
                shares.append(SMBShareInfo(name: name, kind: kind, isSpecialOrHidden: isSpecial, comment: comment))
            }
        }
        return shares
    }
}
