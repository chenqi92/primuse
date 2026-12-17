import Foundation

/// Low-level SMB2/3 tree & file operations built atop `SMBConnection`.
public enum SMBTreeOperations {

    // MARK: - Access Masks, Dispositions, Options, Attributes ([MS-SMB2] 2.2.13)

    public static let fileReadData: UInt32         = 0x0000_0001
    public static let fileListDirectory: UInt32    = 0x0000_0001
    public static let fileWriteData: UInt32        = 0x0000_0002
    public static let fileAppendData: UInt32       = 0x0000_0004
    public static let fileReadEA: UInt32           = 0x0000_0008
    public static let fileWriteEA: UInt32          = 0x0000_0010
    public static let fileExecute: UInt32          = 0x0000_0020
    public static let fileReadAttributes: UInt32   = 0x0000_0080
    public static let fileWriteAttributes: UInt32  = 0x0000_0100
    public static let deleteAccess: UInt32         = 0x0001_0000
    public static let readControl: UInt32          = 0x0002_0000
    public static let synchronize: UInt32          = 0x0010_0000

    // Minimal standard masks (intentionally omitting FILE_READ_EA / FILE_WRITE_EA / READ_CONTROL so
    // Synology DSM 6 `ea support = no` shares and NAS USB FAT32/exFAT volumes never fail with EACCES)
    public static let genericReadAccess: UInt32    = fileReadData | fileReadAttributes | synchronize
    public static let genericWriteAccess: UInt32   = fileWriteData | fileAppendData | fileWriteAttributes | fileReadAttributes | synchronize

    // ShareAccess
    public static let shareRead: UInt32   = 0x0000_0001
    public static let shareWrite: UInt32  = 0x0000_0002
    public static let shareDelete: UInt32 = 0x0000_0004
    public static let shareAll: UInt32    = shareRead | shareWrite | shareDelete

    // CreateDisposition
    public static let supersede: UInt32   = 0x0000_0000
    public static let open: UInt32        = 0x0000_0001
    public static let create: UInt32      = 0x0000_0002
    public static let openIf: UInt32      = 0x0000_0003
    public static let overwrite: UInt32   = 0x0000_0004
    public static let overwriteIf: UInt32 = 0x0000_0005

    // CreateOptions
    public static let directoryFile: UInt32     = 0x0000_0001
    public static let nonDirectoryFile: UInt32  = 0x0000_0040
    public static let deleteOnClose: UInt32     = 0x0000_1000
    public static let openReparsePoint: UInt32  = 0x0020_0000

    // FileAttributes
    public static let attrReadOnly: UInt32      = 0x0000_0001
    public static let attrHidden: UInt32        = 0x0000_0002
    public static let attrDirectory: UInt32     = 0x0000_0010
    public static let attrNormal: UInt32        = 0x0000_0080
    public static let attrReparsePoint: UInt32  = 0x0000_0400

    // MARK: - Path Normalization

    public static func normalizePath(_ path: String) -> String {
        let unified = path.replacingOccurrences(of: "/", with: "\\")
        let parts = unified.split(separator: "\\", omittingEmptySubsequences: true)
        return parts.joined(separator: "\\")
    }

    public static func displayPath(parent: String, childName: String) -> String {
        let cleanParent = parent.split(whereSeparator: { $0 == "/" || $0 == "\\" }).joined(separator: "/")
        return cleanParent.isEmpty ? childName : "\(cleanParent)/\(childName)"
    }

    // MARK: - Packet Body Builders

    public static func buildCreateBody(
        path: String,
        desiredAccess: UInt32,
        fileAttributes: UInt32 = attrNormal,
        shareAccess: UInt32 = shareAll,
        disposition: UInt32,
        createOptions: UInt32 = 0,
        includeAppleAAPLContext: Bool = false
    ) -> Data {
        let norm = normalizePath(path)
        let nameBytes = norm.data(using: .utf16LittleEndian) ?? Data()

        // Fixed body is 56 bytes (StructureSize = 57; dynamic buffer starts at SMB2 offset 64 + 56 = 120)
        var w = BinaryWriter(capacity: 64 + nameBytes.count + (includeAppleAAPLContext ? 64 : 8))
        w.writeUInt16LE(57) // StructureSize
        w.writeUInt8(0)     // SecurityFlags
        w.writeUInt8(0)     // RequestedOplockLevel = NONE
        w.writeUInt32LE(2)  // ImpersonationLevel = Impersonation
        w.writeUInt64LE(0)  // SmbCreateFlags
        w.writeUInt64LE(0)  // Reserved
        w.writeUInt32LE(desiredAccess)
        w.writeUInt32LE(fileAttributes)
        w.writeUInt32LE(shareAccess)
        w.writeUInt32LE(disposition)
        w.writeUInt32LE(createOptions)
        w.writeUInt16LE(120) // NameOffset from SMB2 header start
        w.writeUInt16LE(UInt16(nameBytes.count))

        let ctxPos = w.count
        w.writeUInt32LE(0) // CreateContextsOffset placeholder
        w.writeUInt32LE(0) // CreateContextsLength placeholder

        if nameBytes.isEmpty {
            if !includeAppleAAPLContext {
                // Per [MS-SMB2] 2.2.13: Buffer MUST contain at least 1 byte when both Name and Contexts are empty
                w.writeUInt8(0)
            }
        } else {
            w.writeBytes(nameBytes)
        }

        if includeAppleAAPLContext {
            // Align to 8 bytes relative to SMB2 header (64 + w.count)
            let pad = (8 - ((64 + w.count) % 8)) % 8
            w.writeZeros(pad)
            let ctxOffset = UInt32(64 + w.count)
            let ctxData = buildAppleAAPLServerQueryContext()
            w.patchUInt32LE(at: ctxPos, value: ctxOffset)
            w.patchUInt32LE(at: ctxPos + 4, value: UInt32(ctxData.count))
            w.writeBytes(ctxData)
        }

        return w.data
    }

    /// Apple `AAPL` SMB2 Create Context (`kAAPL_SERVER_QUERY = 1`) negotiated with macOS / Samba `vfs_fruit`.
    private static func buildAppleAAPLServerQueryContext() -> Data {
        let name = Array("AAPL".utf8)
        var payload = BinaryWriter(capacity: 32)
        payload.writeUInt32LE(1) // CommandCode = kAAPL_SERVER_QUERY
        payload.writeUInt32LE(0) // Reserved
        // Bitmask: kAAPL_SERVER_CAPS (0x01) | kAAPL_VOLUME_CAPS (0x02) | kAAPL_MODEL_INFO (0x04)
        payload.writeUInt64LE(0x0000_0007)
        // Client capabilities: SUPPORTS_READ_DIR_ATTR (0x01) | SUPPORTS_OSX_COPYFILE (0x02) | UNIX_BASED (0x04)
        payload.writeUInt64LE(0x0000_0007)

        // SMB2_CREATE_CONTEXT header (16 bytes) + "AAPL" (4 bytes) + 4 pad = 24 bytes -> DataOffset = 24
        var ctx = BinaryWriter(capacity: 24 + payload.count)
        ctx.writeUInt32LE(0)  // Next = 0
        ctx.writeUInt16LE(16) // NameOffset = 16
        ctx.writeUInt16LE(4)  // NameLength = 4
        ctx.writeUInt16LE(0)  // Reserved
        ctx.writeUInt16LE(24) // DataOffset = 24
        ctx.writeUInt32LE(UInt32(payload.count))
        ctx.writeBytes(name)
        ctx.writeZeros(4)     // Pad to 8-byte aligned DataOffset 24
        ctx.writeBytes(payload.data)
        return ctx.data
    }

    public struct CreateResult: Sendable {
        public let fileID: SMBFileID
        public let attributes: SMBFileAttributes
        public let serverSupportsAAPL: Bool
    }

    public static func parseCreateResponse(_ rawPDU: Data) throws -> CreateResult {
        var r = BinaryReader(rawPDU, offset: 64)
        let structSize = try r.readUInt16LE()
        guard structSize == 89 else {
            throw SMBError.malformedPacket("Expected CREATE response size 89, got \(structSize)")
        }
        _ = try r.readUInt8()  // OplockLevel
        _ = try r.readUInt8()  // Flags
        _ = try r.readUInt32LE() // CreateAction
        let cTime = WindowsFileTime.toDate(try r.readUInt64LE())
        let aTime = WindowsFileTime.toDate(try r.readUInt64LE())
        let wTime = WindowsFileTime.toDate(try r.readUInt64LE())
        let chTime = WindowsFileTime.toDate(try r.readUInt64LE())
        let allocSize = Int64(bitPattern: try r.readUInt64LE())
        let eofSize = Int64(bitPattern: try r.readUInt64LE())
        let rawAttrs = try r.readUInt32LE()
        _ = try r.readUInt32LE() // Reserved2
        let persistent = try r.readUInt64LE()
        let volatile = try r.readUInt64LE()
        let ctxOff = Int(try r.readUInt32LE())
        let ctxLen = Int(try r.readUInt32LE())

        var sawAAPL = false
        if ctxLen >= 20, ctxOff >= 64, ctxOff + ctxLen <= rawPDU.count {
            let slice = Data(rawPDU[(rawPDU.startIndex + ctxOff)..<(rawPDU.startIndex + ctxOff + ctxLen)])
            if slice.range(of: Data("AAPL".utf8)) != nil {
                sawAAPL = true
            }
        }

        let attrs = SMBFileAttributes(
            size: max(0, eofSize),
            allocationSize: max(0, allocSize),
            isDirectory: (rawAttrs & attrDirectory) != 0,
            isReadOnly: (rawAttrs & attrReadOnly) != 0,
            isHidden: (rawAttrs & attrHidden) != 0,
            isSymbolicLink: (rawAttrs & attrReparsePoint) != 0,
            creationDate: cTime,
            modificationDate: wTime,
            accessDate: aTime,
            changeDate: chTime,
            rawAttributes: rawAttrs
        )
        return CreateResult(
            fileID: SMBFileID(persistent: persistent, volatile: volatile),
            attributes: attrs,
            serverSupportsAAPL: sawAAPL
        )
    }

    public static func buildCloseBody(fileID: SMBFileID, postQueryAttributes: Bool = false) -> Data {
        var w = BinaryWriter(capacity: 24)
        w.writeUInt16LE(24) // StructureSize
        w.writeUInt16LE(postQueryAttributes ? 0x0001 : 0x0000)
        w.writeUInt32LE(0)  // Reserved
        w.writeUInt64LE(fileID.persistent)
        w.writeUInt64LE(fileID.volatile)
        return w.data
    }

    public static func buildFlushBody(fileID: SMBFileID) -> Data {
        var w = BinaryWriter(capacity: 24)
        w.writeUInt16LE(24)
        w.writeUInt16LE(0)
        w.writeUInt32LE(0)
        w.writeUInt64LE(fileID.persistent)
        w.writeUInt64LE(fileID.volatile)
        return w.data
    }

    public static func buildReadBody(fileID: SMBFileID, offset: UInt64, length: UInt32) -> Data {
        var w = BinaryWriter(capacity: 49)
        w.writeUInt16LE(49) // StructureSize
        w.writeUInt8(0x50)  // Padding hint (offset 80)
        w.writeUInt8(0)     // Flags
        w.writeUInt32LE(length)
        w.writeUInt64LE(offset)
        w.writeUInt64LE(fileID.persistent)
        w.writeUInt64LE(fileID.volatile)
        w.writeUInt32LE(0)  // MinimumCount
        w.writeUInt32LE(0)  // Channel
        w.writeUInt32LE(0)  // RemainingBytes
        w.writeUInt16LE(0)  // ReadChannelInfoOffset
        w.writeUInt16LE(0)  // ReadChannelInfoLength
        w.writeUInt8(0)     // 1-byte Buffer
        return w.data
    }

    public static func parseReadResponse(_ rawPDU: Data) throws -> Data {
        var r = BinaryReader(rawPDU, offset: 64)
        let structSize = try r.readUInt16LE()
        guard structSize == 17 else {
            throw SMBError.malformedPacket("Expected READ response size 17, got \(structSize)")
        }
        let dataOffset = Int(try r.readUInt8())
        _ = try r.readUInt8()
        let dataLen = Int(try r.readUInt32LE())
        guard dataLen > 0 else { return Data() }
        guard dataOffset >= 64, dataOffset + dataLen <= rawPDU.count else {
            throw SMBError.malformedPacket("READ response data [\(dataOffset)..<+\(dataLen)] out of bounds (\(rawPDU.count))")
        }
        return Data(rawPDU[(rawPDU.startIndex + dataOffset)..<(rawPDU.startIndex + dataOffset + dataLen)])
    }

    public static func buildWriteBody(fileID: SMBFileID, offset: UInt64, data: Data) -> Data {
        // StructureSize = 49; fixed fields = 48 bytes -> DataOffset = 64 + 48 = 112 (0x70)
        var w = BinaryWriter(capacity: 48 + max(1, data.count))
        w.writeUInt16LE(49)
        w.writeUInt16LE(112) // DataOffset
        w.writeUInt32LE(UInt32(data.count))
        w.writeUInt64LE(offset)
        w.writeUInt64LE(fileID.persistent)
        w.writeUInt64LE(fileID.volatile)
        w.writeUInt32LE(0) // Channel
        w.writeUInt32LE(0) // RemainingBytes
        w.writeUInt16LE(0) // WriteChannelInfoOffset
        w.writeUInt16LE(0) // WriteChannelInfoLength
        w.writeUInt32LE(0) // Flags
        if data.isEmpty {
            w.writeUInt8(0)
        } else {
            w.writeBytes(data)
        }
        return w.data
    }

    public static func parseWriteResponse(_ rawPDU: Data) throws -> Int {
        var r = BinaryReader(rawPDU, offset: 64)
        let structSize = try r.readUInt16LE()
        guard structSize == 17 else {
            throw SMBError.malformedPacket("Expected WRITE response size 17, got \(structSize)")
        }
        _ = try r.readUInt16LE() // Reserved
        return Int(try r.readUInt32LE())
    }

    // MARK: - Directory Enumeration (`SMB2_QUERY_DIRECTORY`)

    public enum DirectoryInfoClass: UInt8, Sendable {
        case fileDirectoryInformation       = 0x01
        case fileBothDirectoryInformation   = 0x03
        case fileIdBothDirectoryInformation = 0x25
    }

    public static func buildQueryDirectoryBody(
        fileID: SMBFileID,
        infoClass: DirectoryInfoClass,
        flags: UInt8,
        pattern: String = "*",
        outputBufferLength: UInt32 = 65_536
    ) -> Data {
        let patBytes = pattern.data(using: .utf16LittleEndian) ?? Data([0x2A, 0x00])
        // StructureSize = 33; fixed = 32 bytes -> FileNameOffset = 64 + 32 = 96
        var w = BinaryWriter(capacity: 32 + patBytes.count)
        w.writeUInt16LE(33)
        w.writeUInt8(infoClass.rawValue)
        w.writeUInt8(flags)
        w.writeUInt32LE(0) // FileIndex
        w.writeUInt64LE(fileID.persistent)
        w.writeUInt64LE(fileID.volatile)
        w.writeUInt16LE(96)
        w.writeUInt16LE(UInt16(patBytes.count))
        w.writeUInt32LE(outputBufferLength)
        w.writeBytes(patBytes)
        return w.data
    }

    public static func parseQueryDirectoryResponse(
        _ rawPDU: Data,
        infoClass: DirectoryInfoClass,
        parentPath: String
    ) throws -> [SMBDirectoryEntry] {
        var r = BinaryReader(rawPDU, offset: 64)
        let structSize = try r.readUInt16LE()
        guard structSize == 9 else {
            throw SMBError.malformedPacket("Expected QUERY_DIRECTORY response size 9, got \(structSize)")
        }
        let bufOff = Int(try r.readUInt16LE())
        let bufLen = Int(try r.readUInt32LE())
        guard bufLen > 0 else { return [] }
        guard bufOff >= 64, bufOff + bufLen <= rawPDU.count else {
            throw SMBError.malformedPacket("QUERY_DIRECTORY buffer out of bounds")
        }

        let buf = Data(rawPDU[(rawPDU.startIndex + bufOff)..<(rawPDU.startIndex + bufOff + bufLen)])
        var entries: [SMBDirectoryEntry] = []
        var cursor = 0

        let nameFieldOffset: Int
        switch infoClass {
        case .fileDirectoryInformation:
            nameFieldOffset = 64
        case .fileBothDirectoryInformation:
            nameFieldOffset = 94
        case .fileIdBothDirectoryInformation:
            nameFieldOffset = 104
        }

        while cursor + nameFieldOffset <= buf.count {
            var er = BinaryReader(buf, offset: cursor)
            let nextEntryOffset = Int(try er.readUInt32LE())
            _ = try er.readUInt32LE() // FileIndex
            let cTime = WindowsFileTime.toDate(try er.readUInt64LE())
            let aTime = WindowsFileTime.toDate(try er.readUInt64LE())
            let wTime = WindowsFileTime.toDate(try er.readUInt64LE())
            let chTime = WindowsFileTime.toDate(try er.readUInt64LE())
            let eofSize = Int64(bitPattern: try er.readUInt64LE())
            let allocSize = Int64(bitPattern: try er.readUInt64LE())
            let rawAttrs = try er.readUInt32LE()
            let fileNameLen = Int(try er.readUInt32LE())

            try er.seek(to: cursor + nameFieldOffset)
            guard er.remainingCount >= fileNameLen else { break }
            let name = try er.readUTF16LEString(byteCount: fileNameLen)

            if !name.isEmpty && name != "." && name != ".." {
                let attrs = SMBFileAttributes(
                    size: max(0, eofSize),
                    allocationSize: max(0, allocSize),
                    isDirectory: (rawAttrs & attrDirectory) != 0,
                    isReadOnly: (rawAttrs & attrReadOnly) != 0,
                    isHidden: (rawAttrs & attrHidden) != 0 || name.hasPrefix("."),
                    isSymbolicLink: (rawAttrs & attrReparsePoint) != 0,
                    creationDate: cTime,
                    modificationDate: wTime,
                    accessDate: aTime,
                    changeDate: chTime,
                    rawAttributes: rawAttrs
                )
                entries.append(
                    SMBDirectoryEntry(
                        name: name,
                        path: displayPath(parent: parentPath, childName: name),
                        attributes: attrs
                    )
                )
            }

            if nextEntryOffset == 0 {
                break
            }
            guard nextEntryOffset > 0, cursor + nextEntryOffset <= buf.count else {
                break
            }
            cursor += nextEntryOffset
        }

        return entries
    }

    // MARK: - `SMB2_SET_INFO` (Rename / Delete / Truncate)

    public static func buildSetInfoBody(
        fileID: SMBFileID,
        infoType: UInt8 = 0x01, // SMB2_0_INFO_FILE
        fileInfoClass: UInt8,
        buffer: Data
    ) -> Data {
        // StructureSize = 33; fixed = 32 bytes -> BufferOffset = 64 + 32 = 96
        var w = BinaryWriter(capacity: 32 + buffer.count)
        w.writeUInt16LE(33)
        w.writeUInt8(infoType)
        w.writeUInt8(fileInfoClass)
        w.writeUInt32LE(UInt32(buffer.count))
        w.writeUInt16LE(96)
        w.writeUInt16LE(0) // Reserved
        w.writeUInt32LE(0) // AdditionalInformation
        w.writeUInt64LE(fileID.persistent)
        w.writeUInt64LE(fileID.volatile)
        w.writeBytes(buffer)
        return w.data
    }

    public static func buildRenameInfoBuffer(targetPath: String, replaceIfExists: Bool) -> Data {
        let norm = normalizePath(targetPath)
        let nameBytes = norm.data(using: .utf16LittleEndian) ?? Data()
        var w = BinaryWriter(capacity: 20 + nameBytes.count)
        w.writeUInt8(replaceIfExists ? 1 : 0)
        w.writeZeros(7)
        w.writeUInt64LE(0) // RootDirectory = 0
        w.writeUInt32LE(UInt32(nameBytes.count))
        w.writeBytes(nameBytes)
        return w.data
    }

    public static func buildDispositionDeleteBuffer() -> Data {
        Data([0x01])
    }

    // MARK: - `SMB2_IOCTL` (Named Pipe RPC & Server-Side CopyChunk)

    public static func buildIOCTLBody(
        ctlCode: UInt32,
        fileID: SMBFileID,
        input: Data,
        maxOutputResponse: UInt32 = 65_536,
        isFSCTL: Bool = true
    ) -> Data {
        // StructureSize = 57; fixed = 56 bytes -> InputOffset = 64 + 56 = 120
        var w = BinaryWriter(capacity: 56 + max(1, input.count))
        w.writeUInt16LE(57)
        w.writeUInt16LE(0) // Reserved
        w.writeUInt32LE(ctlCode)
        w.writeUInt64LE(fileID.persistent)
        w.writeUInt64LE(fileID.volatile)
        w.writeUInt32LE(input.isEmpty ? 0 : 120) // InputOffset
        w.writeUInt32LE(UInt32(input.count))
        w.writeUInt32LE(0) // MaxInputResponse
        w.writeUInt32LE(0) // OutputOffset
        w.writeUInt32LE(0) // OutputCount
        w.writeUInt32LE(maxOutputResponse)
        w.writeUInt32LE(isFSCTL ? 0x0000_0001 : 0) // SMB2_0_IOCTL_IS_FSCTL
        w.writeUInt32LE(0) // Reserved2
        if input.isEmpty {
            w.writeUInt8(0)
        } else {
            w.writeBytes(input)
        }
        return w.data
    }

    public static func parseIOCTLResponse(_ rawPDU: Data) throws -> Data {
        var r = BinaryReader(rawPDU, offset: 64)
        let structSize = try r.readUInt16LE()
        guard structSize == 49 else {
            throw SMBError.malformedPacket("Expected IOCTL response size 49, got \(structSize)")
        }
        _ = try r.readUInt16LE() // Reserved
        _ = try r.readUInt32LE() // CtlCode
        _ = try r.readBytes(16)  // FileId
        _ = try r.readUInt32LE() // InputOffset
        _ = try r.readUInt32LE() // InputCount
        let outOff = Int(try r.readUInt32LE())
        let outLen = Int(try r.readUInt32LE())
        guard outLen > 0 else { return Data() }
        guard outOff >= 64, outOff + outLen <= rawPDU.count else {
            throw SMBError.malformedPacket("IOCTL output [\(outOff)..<+\(outLen)] out of bounds (\(rawPDU.count))")
        }
        return Data(rawPDU[(rawPDU.startIndex + outOff)..<(rawPDU.startIndex + outOff + outLen)])
    }

    // MARK: - `SMB2_CHANGE_NOTIFY` ([MS-SMB2] 2.2.35)

    public static func buildChangeNotifyBody(
        fileID: SMBFileID,
        watchTree: Bool,
        completionFilter: UInt32 = 0x0000_017F,
        outputBufferLength: UInt32 = 65_536
    ) -> Data {
        var w = BinaryWriter(capacity: 32)
        w.writeUInt16LE(32)
        w.writeUInt16LE(watchTree ? 0x0001 : 0x0000)
        w.writeUInt32LE(outputBufferLength)
        w.writeUInt64LE(fileID.persistent)
        w.writeUInt64LE(fileID.volatile)
        w.writeUInt32LE(completionFilter)
        w.writeUInt32LE(0) // Reserved
        return w.data
    }

    public static func parseChangeNotifyResponse(_ rawPDU: Data) throws -> [SMBChangeEvent] {
        var r = BinaryReader(rawPDU, offset: 64)
        let structSize = try r.readUInt16LE()
        guard structSize == 9 else {
            throw SMBError.malformedPacket("Expected CHANGE_NOTIFY response size 9, got \(structSize)")
        }
        let bufOff = Int(try r.readUInt16LE())
        let bufLen = Int(try r.readUInt32LE())
        guard bufLen >= 12, bufOff >= 64, bufOff + bufLen <= rawPDU.count else {
            return []
        }
        let buf = Data(rawPDU[(rawPDU.startIndex + bufOff)..<(rawPDU.startIndex + bufOff + bufLen)])
        var events: [SMBChangeEvent] = []
        var cursor = 0
        while cursor + 12 <= buf.count {
            var er = BinaryReader(buf, offset: cursor)
            let nextOff = Int(try er.readUInt32LE())
            let rawAction = try er.readUInt32LE()
            let nameLen = Int(try er.readUInt32LE())
            guard er.remainingCount >= nameLen else { break }
            let rawName = try er.readUTF16LEString(byteCount: nameLen)
            let normalized = rawName.replacingOccurrences(of: "\\", with: "/")
            if let action = SMBChangeEvent.Action(rawValue: rawAction) {
                events.append(SMBChangeEvent(action: action, relativePath: normalized))
            }
            if nextOff == 0 { break }
            guard nextOff > 0, cursor + nextOff <= buf.count else { break }
            cursor += nextOff
        }
        return events
    }
}
