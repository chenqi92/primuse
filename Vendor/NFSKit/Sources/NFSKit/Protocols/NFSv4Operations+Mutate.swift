import Darwin
import Foundation

extension NFSv4Session {
    struct ListedChild: Sendable {
        let entry: NFSDirectoryEntry
        let fileHandle: Data?
    }

    func listDirectory(dirFH: Data) async throws -> [ListedChild] {
        var cookie: UInt64 = 0
        var cookieVerf = Data(repeating: 0, count: 8)
        var results: [ListedChild] = []
        var seen: Set<String> = []

        while true {
            var w = XDRWriter(capacity: 128)
            w.writeUInt32(Self.opPutfh)
            w.writeOpaque(dirFH)
            w.writeUInt32(Self.opReaddir)
            w.writeUInt64(cookie)
            w.writeFixedOpaque(cookieVerf)
            w.writeUInt32(32_768)  // dircount
            w.writeUInt32(131_072) // maxcount
            w.writeUInt32Array([Self.attrWord0Readdir, Self.attrWord1Common])

            var r = try await compound(opCount: 2, opsData: w.data, operation: "readdir")
            try expectOpResult(&r, expectedOp: Self.opPutfh, operation: "putfh")
            try expectOpResult(&r, expectedOp: Self.opReaddir, operation: "readdir")

            cookieVerf = try r.readFixedOpaque(count: 8)
            var batch = 0
            while try r.readBool() {
                cookie = try r.readUInt64()
                let name = try r.readString(maxLength: 1024)
                let decoded = try Self.decodeFattr4(&r)
                batch += 1
                guard name != ".", name != "..", seen.insert(name).inserted else { continue }
                let attrs = decoded.attributes
                results.append(ListedChild(
                    entry: NFSDirectoryEntry(
                        name: name,
                        type: attrs.type,
                        mode: attrs.mode,
                        size: attrs.size,
                        mtimeSeconds: attrs.mtimeSeconds,
                        mtimeNanoseconds: attrs.mtimeNanoseconds,
                        ctimeSeconds: attrs.ctimeSeconds,
                        ctimeNanoseconds: attrs.ctimeNanoseconds
                    ),
                    fileHandle: decoded.fileHandle
                ))
            }
            let eof = try r.readBool()
            if eof || batch == 0 {
                break
            }
        }
        return results
    }

    // MARK: - Stateful File Open / Read / Write / Close

    struct OpenedFile: Sendable {
        let fh: Data
        let stateID: StateID4
        let owner: OpenOwnerLease
    }

    func openForRead(parentDirFH: Data, fileName: String) async throws -> OpenedFile {
        var owner = checkoutOpenOwner()
        let seq = owner.takeSeqID()
        var w = XDRWriter(capacity: 224)
        w.writeUInt32(Self.opPutfh)
        w.writeOpaque(parentDirFH)
        w.writeUInt32(Self.opOpen)
        w.writeUInt32(seq)
        w.writeUInt32(0x0000_0001) // OPEN4_SHARE_ACCESS_READ
        w.writeUInt32(0x0000_0000) // OPEN4_SHARE_DENY_NONE
        w.writeUInt64(clientID)
        w.writeOpaque(owner.ownerBytes)
        w.writeUInt32(0)           // OPEN4_NOCREATE
        w.writeUInt32(0)           // CLAIM_NULL
        w.writeString(fileName)
        w.writeUInt32(Self.opGetfh)

        var r = try await compound(opCount: 3, opsData: w.data, operation: "open_read")
        try expectOpResult(&r, expectedOp: Self.opPutfh, operation: "putfh")
        try expectOpResult(&r, expectedOp: Self.opOpen, operation: "open_read")
        var stateID = try Self.readStateID(&r)
        try Self.skipOpenResTail(&r, outRflags: &stateID, confirmHandler: nil)
        try expectOpResult(&r, expectedOp: Self.opGetfh, operation: "getfh")
        let fh = try r.readOpaque(maxLength: 128)

        if minorVersion == 0, stateID.needsConfirm {
            let confirmed = try await confirmOpenV40(fh: fh, stateID: stateID.value, nextSeq: owner.takeSeqID())
            return OpenedFile(fh: fh, stateID: confirmed, owner: owner)
        }
        return OpenedFile(fh: fh, stateID: stateID.value, owner: owner)
    }

    func openForWrite(
        parentDirFH: Data,
        fileName: String,
        exclusive: Bool,
        mode: UInt32
    ) async throws -> OpenedFile {
        var owner = checkoutOpenOwner()
        let seq = owner.takeSeqID()
        var w = XDRWriter(capacity: 256)
        w.writeUInt32(Self.opPutfh)
        w.writeOpaque(parentDirFH)
        w.writeUInt32(Self.opOpen)
        w.writeUInt32(seq)
        w.writeUInt32(0x0000_0003) // OPEN4_SHARE_ACCESS_BOTH
        w.writeUInt32(0x0000_0000) // OPEN4_SHARE_DENY_NONE
        w.writeUInt64(clientID)
        w.writeOpaque(owner.ownerBytes)
        w.writeUInt32(1)           // OPEN4_CREATE
        // createmode4: UNCHECKED4 = 0, GUARDED4 = 1
        w.writeUInt32(exclusive ? 1 : 0)
        // createattrs: fattr4 setting SIZE=0 (when !exclusive) and MODE
        Self.writeCreateFattr4(&w, mode: mode, truncateZero: !exclusive)
        w.writeUInt32(0)           // CLAIM_NULL
        w.writeString(fileName)
        w.writeUInt32(Self.opGetfh)

        var r = try await compound(opCount: 3, opsData: w.data, operation: "open_write")
        try expectOpResult(&r, expectedOp: Self.opPutfh, operation: "putfh")
        try expectOpResult(&r, expectedOp: Self.opOpen, operation: "open_write")
        var stateID = try Self.readStateID(&r)
        try Self.skipOpenResTail(&r, outRflags: &stateID, confirmHandler: nil)
        try expectOpResult(&r, expectedOp: Self.opGetfh, operation: "getfh")
        let fh = try r.readOpaque(maxLength: 128)

        if minorVersion == 0, stateID.needsConfirm {
            let confirmed = try await confirmOpenV40(fh: fh, stateID: stateID.value, nextSeq: owner.takeSeqID())
            return OpenedFile(fh: fh, stateID: confirmed, owner: owner)
        }
        return OpenedFile(fh: fh, stateID: stateID.value, owner: owner)
    }

    private func ioStateID(for sid: StateID4) -> StateID4 {
        minorVersion >= 1 ? StateID4(seqid: 0, other: sid.other) : sid
    }

    func readChunk(opened: OpenedFile, offset: UInt64, count: Int) async throws -> (data: Data, eof: Bool) {
        var w = XDRWriter(capacity: 112)
        w.writeUInt32(Self.opPutfh)
        w.writeOpaque(opened.fh)
        w.writeUInt32(Self.opRead)
        Self.writeStateID(&w, ioStateID(for: opened.stateID))
        w.writeUInt64(offset)
        w.writeUInt32(UInt32(clamping: count))

        var r = try await compound(opCount: 2, opsData: w.data, operation: "read")
        try expectOpResult(&r, expectedOp: Self.opPutfh, operation: "putfh")
        try expectOpResult(&r, expectedOp: Self.opRead, operation: "read")
        let eof = try r.readBool()
        let bytes = try r.readOpaque(maxLength: count + 4096)
        return (bytes, eof)
    }

    func writeChunk(opened: OpenedFile, offset: UInt64, data: Data.SubSequence) async throws -> Int {
        var w = XDRWriter(capacity: 128 + data.count)
        w.writeUInt32(Self.opPutfh)
        w.writeOpaque(opened.fh)
        w.writeUInt32(Self.opWrite)
        Self.writeStateID(&w, ioStateID(for: opened.stateID))
        w.writeUInt64(offset)
        w.writeUInt32(2) // FILE_SYNC4
        w.writeOpaqueSlice(data)

        var r = try await compound(opCount: 2, opsData: w.data, operation: "write")
        try expectOpResult(&r, expectedOp: Self.opPutfh, operation: "putfh")
        try expectOpResult(&r, expectedOp: Self.opWrite, operation: "write")
        let written = Int(try r.readUInt32())
        return written
    }

    func closeFile(_ opened: OpenedFile) async {
        var owner = opened.owner
        let seq = owner.takeSeqID()
        var w = XDRWriter(capacity: 96)
        w.writeUInt32(Self.opPutfh)
        w.writeOpaque(opened.fh)
        w.writeUInt32(Self.opClose)
        w.writeUInt32(seq)
        Self.writeStateID(&w, opened.stateID)
        do {
            var r = try await compound(opCount: 2, opsData: w.data, operation: "close")
            try expectOpResult(&r, expectedOp: Self.opPutfh, operation: "putfh")
            try expectOpResult(&r, expectedOp: Self.opClose, operation: "close")
            checkinOpenOwner(owner)
        } catch {
            // Do not recycle open_owner4 on failed CLOSE so v4.0 seqid can never desync.
        }
    }

    func makeDirectory(parentDirFH: Data, name: String, mode: UInt32) async throws -> Data {
        var w = XDRWriter(capacity: 160)
        w.writeUInt32(Self.opPutfh)
        w.writeOpaque(parentDirFH)
        w.writeUInt32(Self.opCreate)
        w.writeUInt32(NFSFileType.directory.rawValue) // NF4DIR = 2
        w.writeString(name)
        Self.writeCreateFattr4(&w, mode: mode, truncateZero: false)
        w.writeUInt32(Self.opGetfh)

        var r = try await compound(opCount: 3, opsData: w.data, operation: "mkdir")
        try expectOpResult(&r, expectedOp: Self.opPutfh, operation: "putfh")
        try expectOpResult(&r, expectedOp: Self.opCreate, operation: "mkdir")
        // change_info4 (bool + uint64 + uint64) + attrset bitmap4
        _ = try r.readBool()
        _ = try r.readUInt64()
        _ = try r.readUInt64()
        _ = try r.readUInt32Array(maxElements: 16)
        try expectOpResult(&r, expectedOp: Self.opGetfh, operation: "getfh")
        return try r.readOpaque(maxLength: 128)
    }

    func removeItem(parentDirFH: Data, name: String) async throws {
        var w = XDRWriter(capacity: 128)
        w.writeUInt32(Self.opPutfh)
        w.writeOpaque(parentDirFH)
        w.writeUInt32(Self.opRemove)
        w.writeString(name)

        var r = try await compound(opCount: 2, opsData: w.data, operation: "remove-compound")
        try expectOpResult(&r, expectedOp: Self.opPutfh, operation: "putfh")
        try expectOpResult(&r, expectedOp: Self.opRemove, operation: "remove")
    }

    func renameItem(
        fromDirFH: Data,
        fromName: String,
        toDirFH: Data,
        toName: String
    ) async throws {
        var w = XDRWriter(capacity: 256)
        w.writeUInt32(Self.opPutfh)
        w.writeOpaque(fromDirFH)
        w.writeUInt32(Self.opSavefh)
        w.writeUInt32(Self.opPutfh)
        w.writeOpaque(toDirFH)
        w.writeUInt32(Self.opRename)
        w.writeString(fromName)
        w.writeString(toName)

        var r = try await compound(opCount: 4, opsData: w.data, operation: "rename")
        try expectOpResult(&r, expectedOp: Self.opPutfh, operation: "putfh_src")
        try expectOpResult(&r, expectedOp: Self.opSavefh, operation: "savefh")
        try expectOpResult(&r, expectedOp: Self.opPutfh, operation: "putfh_dst")
        try expectOpResult(&r, expectedOp: Self.opRename, operation: "rename")
    }

    // MARK: - Internal Wire Parsers

    private struct ParsedOpenState {
        let value: StateID4
        var needsConfirm = false
    }

    private static func readStateID(_ r: inout XDRReader) throws -> ParsedOpenState {
        let seq = try r.readUInt32()
        let other = try r.readFixedOpaque(count: 12)
        return ParsedOpenState(value: StateID4(seqid: seq, other: other))
    }

    private static func writeStateID(_ w: inout XDRWriter, _ sid: StateID4) {
        w.writeUInt32(sid.seqid)
        w.writeFixedOpaque(sid.other)
    }

    private static func skipOpenResTail(
        _ r: inout XDRReader,
        outRflags: inout ParsedOpenState,
        confirmHandler: (() -> Void)?
    ) throws {
        _ = confirmHandler
        // cinfo: change_info4 = atomic(bool) + before(uint64) + after(uint64)
        _ = try r.readBool()
        _ = try r.readUInt64()
        _ = try r.readUInt64()
        let rflags = try r.readUInt32()
        outRflags.needsConfirm = (rflags & 0x0000_0002) != 0 // OPEN4_RESULT_CONFIRM
        _ = try r.readUInt32Array(maxElements: 16) // attrset bitmap4
        // delegation: open_delegation_type4
        let delegType = try r.readUInt32()
        switch delegType {
        case 0: // OPEN_DELEGATE_NONE
            break
        case 1: // OPEN_DELEGATE_READ
            _ = try r.readUInt32(); _ = try r.readFixedOpaque(count: 12) // stateid4
            _ = try r.readBool() // recall
            try skipNFSAce4(&r)
        case 2: // OPEN_DELEGATE_WRITE
            _ = try r.readUInt32(); _ = try r.readFixedOpaque(count: 12) // stateid4
            _ = try r.readBool() // recall
            let limitBy = try r.readUInt32()
            if limitBy == 1 {
                _ = try r.readUInt64()
            } else {
                _ = try r.readUInt32()
                _ = try r.readUInt32()
            }
            try skipNFSAce4(&r)
        case 3: // OPEN_DELEGATE_NONE_EXT (v4.1)
            let why = try r.readUInt32()
            if why == 1 || why == 2 { // WND4_CONTENTION / WND4_RESOURCE
                _ = try r.readBool()
            }
        default:
            break
        }
    }

    private static func skipNFSAce4(_ r: inout XDRReader) throws {
        _ = try r.readUInt32() // type
        _ = try r.readUInt32() // flag
        _ = try r.readUInt32() // access_mask
        _ = try r.readString(maxLength: 1024) // who
    }

    private func lastParsedOpenRflags(_ r: inout XDRReader) -> UInt32 { 0 }

    private func confirmOpenV40(fh: Data, stateID: StateID4, nextSeq: UInt32) async throws -> StateID4 {
        var w = XDRWriter(capacity: 96)
        w.writeUInt32(Self.opPutfh)
        w.writeOpaque(fh)
        w.writeUInt32(Self.opOpenConfirm)
        Self.writeStateID(&w, stateID)
        w.writeUInt32(nextSeq)

        var r = try await compound(opCount: 2, opsData: w.data, operation: "open_confirm")
        try expectOpResult(&r, expectedOp: Self.opPutfh, operation: "putfh")
        try expectOpResult(&r, expectedOp: Self.opOpenConfirm, operation: "open_confirm")
        return try Self.readStateID(&r).value
    }

    private static func writeCreateFattr4(_ w: inout XDRWriter, mode: UInt32, truncateZero: Bool) {
        var attrBuf = XDRWriter(capacity: 16)
        let w0: UInt32 = truncateZero ? (1 << 4) : 0 // FATTR4_SIZE = bit 4
        let w1: UInt32 = (1 << 1)                    // FATTR4_MODE = bit 33 -> word 1 bit 1
        if truncateZero {
            attrBuf.writeUInt64(0)
        }
        attrBuf.writeUInt32(mode)
        w.writeUInt32Array([w0, w1])
        w.writeOpaque(attrBuf.data)
    }
}
