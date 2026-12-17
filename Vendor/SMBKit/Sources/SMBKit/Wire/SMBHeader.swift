import Foundation

/// SMB2 Header Flags ([MS-SMB2] 2.2.1.1 / 2.2.1.2).
public struct SMBHeaderFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let serverToRedirector = SMBHeaderFlags(rawValue: 0x0000_0001)
    public static let asyncCommand       = SMBHeaderFlags(rawValue: 0x0000_0002)
    public static let relatedOperations  = SMBHeaderFlags(rawValue: 0x0000_0004)
    public static let signed             = SMBHeaderFlags(rawValue: 0x0000_0008)
    public static let dfsOperations      = SMBHeaderFlags(rawValue: 0x1000_0000)
    public static let replayOperation    = SMBHeaderFlags(rawValue: 0x2000_0000)
}

/// 64-byte SMB2/3 Packet Header ([MS-SMB2] 2.2.1).
public struct SMB2Header: Sendable, Equatable {
    public static let byteSize = 64
    public static let protocolMagic: [UInt8] = [0xFE, 0x53, 0x4D, 0x42] // \xFESMB

    public var creditCharge: UInt16
    public var status: NTStatus
    public var command: SMBCommand
    public var creditRequestResponse: UInt16
    public var flags: SMBHeaderFlags
    public var nextCommand: UInt32
    public var messageID: UInt64
    public var treeID: UInt32
    public var asyncID: UInt64
    public var sessionID: UInt64
    public var signature: Data

    public init(
        creditCharge: UInt16 = 1,
        status: NTStatus = .success,
        command: SMBCommand,
        creditRequestResponse: UInt16 = 32,
        flags: SMBHeaderFlags = [],
        nextCommand: UInt32 = 0,
        messageID: UInt64 = 0,
        treeID: UInt32 = 0,
        asyncID: UInt64 = 0,
        sessionID: UInt64 = 0,
        signature: Data = Data(count: 16)
    ) {
        self.creditCharge = creditCharge
        self.status = status
        self.command = command
        self.creditRequestResponse = creditRequestResponse
        self.flags = flags
        self.nextCommand = nextCommand
        self.messageID = messageID
        self.treeID = treeID
        self.asyncID = asyncID
        self.sessionID = sessionID
        self.signature = signature.count == 16 ? signature : Data(count: 16)
    }

    public func encode(into writer: inout BinaryWriter) {
        writer.writeBytes(Self.protocolMagic)
        writer.writeUInt16LE(64)
        writer.writeUInt16LE(creditCharge)
        writer.writeUInt32LE(status.rawValue)
        writer.writeUInt16LE(command.rawValue)
        writer.writeUInt16LE(creditRequestResponse)
        writer.writeUInt32LE(flags.rawValue)
        writer.writeUInt32LE(nextCommand)
        writer.writeUInt64LE(messageID)
        if flags.contains(.asyncCommand) {
            writer.writeUInt64LE(asyncID)
        } else {
            writer.writeUInt32LE(0) // Reserved / ProcessId
            writer.writeUInt32LE(treeID)
        }
        writer.writeUInt64LE(sessionID)
        writer.writeBytes(signature)
    }

    public func encoded() -> Data {
        var w = BinaryWriter(capacity: 64)
        encode(into: &w)
        return w.data
    }

    public static func decode(from data: Data, at offset: Int = 0) throws -> SMB2Header {
        var r = BinaryReader(data, offset: offset)
        let magic = try r.readBytes(4)
        guard Array(magic) == Self.protocolMagic else {
            throw SMBError.malformedPacket("Expected \\xFESMB magic, got \(Array(magic))")
        }
        let structSize = try r.readUInt16LE()
        guard structSize == 64 else {
            throw SMBError.malformedPacket("Expected SMB2 header size 64, got \(structSize)")
        }
        let creditCharge = try r.readUInt16LE()
        let status = NTStatus(rawValue: try r.readUInt32LE())
        let rawCmd = try r.readUInt16LE()
        guard let command = SMBCommand(rawValue: rawCmd) else {
            throw SMBError.malformedPacket("Unknown SMB2 command 0x\(String(rawCmd, radix: 16))")
        }
        let creditReqResp = try r.readUInt16LE()
        let flags = SMBHeaderFlags(rawValue: try r.readUInt32LE())
        let nextCommand = try r.readUInt32LE()
        let messageID = try r.readUInt64LE()
        var treeID: UInt32 = 0
        var asyncID: UInt64 = 0
        if flags.contains(.asyncCommand) {
            asyncID = try r.readUInt64LE()
        } else {
            _ = try r.readUInt32LE()
            treeID = try r.readUInt32LE()
        }
        let sessionID = try r.readUInt64LE()
        let signature = try r.readBytes(16)
        return SMB2Header(
            creditCharge: creditCharge,
            status: status,
            command: command,
            creditRequestResponse: creditReqResp,
            flags: flags,
            nextCommand: nextCommand,
            messageID: messageID,
            treeID: treeID,
            asyncID: asyncID,
            sessionID: sessionID,
            signature: signature
        )
    }

    /// Splits a single or compound SMB2 payload into individual `(header, rawPDU)` slices.
    public static func splitCompoundChain(_ frame: Data) throws -> [(header: SMB2Header, rawPDU: Data)] {
        var results: [(SMB2Header, Data)] = []
        var cursor = 0
        while cursor < frame.count {
            guard cursor + 64 <= frame.count else {
                throw SMBError.malformedPacket("Truncated compound PDU at \(cursor)/\(frame.count)")
            }
            let header = try SMB2Header.decode(from: frame, at: cursor)
            if header.nextCommand == 0 {
                let pdu = Data(frame[(frame.startIndex + cursor)..<frame.endIndex])
                results.append((header, pdu))
                break
            } else {
                let step = Int(header.nextCommand)
                guard step >= 64, cursor + step <= frame.count else {
                    throw SMBError.malformedPacket("Invalid NextCommand \(step) at \(cursor)/\(frame.count)")
                }
                let pdu = Data(frame[(frame.startIndex + cursor)..<(frame.startIndex + cursor + step)])
                results.append((header, pdu))
                cursor += step
            }
        }
        return results
    }
}

/// 52-byte SMB 3.x Encrypted Transform Header ([MS-SMB2] 2.2.41).
public struct SMB2TransformHeader: Sendable, Equatable {
    public static let byteSize = 52
    public static let protocolMagic: [UInt8] = [0xFD, 0x53, 0x4D, 0x42] // \xFDSMB

    public var signature: Data       // 16-byte AEAD tag
    public var nonce: Data           // 16-byte field (11B CCM or 12B GCM + zero pad)
    public var originalMessageSize: UInt32
    public var flags: UInt16         // 0x0001
    public var sessionID: UInt64

    public init(
        signature: Data = Data(count: 16),
        nonce: Data,
        originalMessageSize: UInt32,
        flags: UInt16 = 0x0001,
        sessionID: UInt64
    ) {
        self.signature = signature.count == 16 ? signature : Data(count: 16)
        var paddedNonce = Data(nonce.prefix(16))
        if paddedNonce.count < 16 {
            paddedNonce.append(Data(count: 16 - paddedNonce.count))
        }
        self.nonce = paddedNonce
        self.originalMessageSize = originalMessageSize
        self.flags = flags
        self.sessionID = sessionID
    }

    /// 32-byte Associated Authenticated Data (bytes 20..<52 of Transform Header).
    public var aad: Data {
        var w = BinaryWriter(capacity: 32)
        w.writeBytes(nonce)
        w.writeUInt32LE(originalMessageSize)
        w.writeUInt16LE(0) // Reserved
        w.writeUInt16LE(flags)
        w.writeUInt64LE(sessionID)
        return w.data
    }

    public func encoded() -> Data {
        var w = BinaryWriter(capacity: 52)
        w.writeBytes(Self.protocolMagic)
        w.writeBytes(signature)
        w.writeBytes(aad)
        return w.data
    }

    public static func decode(from frame: Data) throws -> (header: SMB2TransformHeader, ciphertext: Data) {
        guard frame.count > 52 else {
            throw SMBError.malformedPacket("Transform frame too short (\(frame.count) bytes)")
        }
        var r = BinaryReader(frame)
        let magic = try r.readBytes(4)
        guard Array(magic) == Self.protocolMagic else {
            throw SMBError.malformedPacket("Expected \\xFDSMB transform magic")
        }
        let sig = try r.readBytes(16)
        let nonce = try r.readBytes(16)
        let origSize = try r.readUInt32LE()
        _ = try r.readUInt16LE()
        let flags = try r.readUInt16LE()
        let sessionID = try r.readUInt64LE()
        let ct = Data(frame[(frame.startIndex + 52)..<frame.endIndex])
        return (
            SMB2TransformHeader(
                signature: sig,
                nonce: nonce,
                originalMessageSize: origSize,
                flags: flags,
                sessionID: sessionID
            ),
            ct
        )
    }
}
