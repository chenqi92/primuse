import Darwin
import Foundation

/// RFC 5531 ONC RPC v2 UNIX (`AUTH_SYS`) credential.
public struct RPCUnixAuth: Sendable, Equatable {
    public var machineName: String
    public var uid: UInt32
    public var gid: UInt32
    public var auxiliaryGIDs: [UInt32]

    public init(
        machineName: String = "apple-client",
        uid: UInt32? = nil,
        gid: UInt32? = nil,
        auxiliaryGIDs: [UInt32] = []
    ) {
        self.machineName = machineName
        self.uid = uid ?? UInt32(getuid())
        self.gid = gid ?? UInt32(getgid())
        self.auxiliaryGIDs = Array(auxiliaryGIDs.prefix(16))
    }

    public func encodedBody() -> Data {
        var w = XDRWriter(capacity: 64)
        w.writeUInt32(UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)))
        // RFC 5531 limits machinename in authsys_parms to 255 bytes
        let safeHost = String(machineName.prefix(64))
        w.writeString(safeHost)
        w.writeUInt32(uid)
        w.writeUInt32(gid)
        w.writeUInt32Array(auxiliaryGIDs)
        return w.data
    }
}

/// RFC 5531 ONC RPC v2 Call and Reply message framing.
public enum ONCRPCMessage {
    public static let rpcVersion: UInt32 = 2
    public static let msgTypeCall: UInt32 = 0
    public static let msgTypeReply: UInt32 = 1

    public static let authNone: UInt32 = 0
    public static let authSys: UInt32 = 1

    public static func encodeCall(
        xid: UInt32,
        program: UInt32,
        version: UInt32,
        procedure: UInt32,
        auth: RPCUnixAuth?,
        arguments: Data
    ) -> Data {
        var w = XDRWriter(capacity: 96 + arguments.count)
        w.writeUInt32(xid)
        w.writeUInt32(msgTypeCall)
        w.writeUInt32(rpcVersion)
        w.writeUInt32(program)
        w.writeUInt32(version)
        w.writeUInt32(procedure)

        if let auth {
            w.writeUInt32(authSys)
            w.writeOpaque(auth.encodedBody())
        } else {
            w.writeUInt32(authNone)
            w.writeOpaque(Data())
        }
        // Verifier: AUTH_NONE
        w.writeUInt32(authNone)
        w.writeOpaque(Data())
        w.writeRawBytes(arguments)
        return w.data
    }

    public struct DecodedReply: Sendable {
        public let xid: UInt32
        public let payload: Data
    }

    public static func decodeReply(_ record: Data) throws -> DecodedReply {
        var r = XDRReader(data: record)
        let xid = try r.readUInt32()
        let mtype = try r.readUInt32()
        guard mtype == msgTypeReply else {
            throw NFSError.rpcFailure("Expected RPC REPLY (1), got \(mtype)")
        }
        let replyStat = try r.readUInt32()
        if replyStat != 0 {
            // MSG_DENIED (1)
            let rejectStat = try r.readUInt32()
            if rejectStat == 0 {
                let low = try r.readUInt32()
                let high = try r.readUInt32()
                throw NFSError.rpcFailure("RPC version mismatch (server supports \(low)...\(high))")
            } else {
                let authStat = try r.readUInt32()
                throw NFSError.transportError("RPC authentication rejected (auth_stat=\(authStat))", posixCode: EACCES)
            }
        }
        // Verifier (flavor + body)
        _ = try r.readUInt32()
        _ = try r.readOpaque(maxLength: 400)

        let acceptStat = try r.readUInt32()
        switch acceptStat {
        case 0: // SUCCESS
            let start = record.startIndex + r.offset
            return DecodedReply(xid: xid, payload: Data(record[start..<record.endIndex]))
        case 1: // PROG_UNAVAIL
            throw NFSError.transportError("RPC program unavailable", posixCode: EOPNOTSUPP)
        case 2: // PROG_MISMATCH
            let low = try r.readUInt32()
            let high = try r.readUInt32()
            throw NFSError.transportError("RPC program version mismatch (\(low)...\(high))", posixCode: EPROTONOSUPPORT)
        case 3: // PROC_UNAVAIL
            throw NFSError.transportError("RPC procedure unavailable", posixCode: EOPNOTSUPP)
        case 4: // GARBAGE_ARGS
            throw NFSError.malformedPacket("RPC server reported GARBAGE_ARGS")
        default:
            throw NFSError.rpcFailure("RPC accept_stat=\(acceptStat)")
        }
    }

    /// Wraps an RPC message in a single RFC 5531 Section 11 TCP Record Marking frame.
    public static func frameRecord(_ rpcPayload: Data) -> Data {
        var frame = Data(capacity: 4 + rpcPayload.count)
        let header = UInt32(0x8000_0000) | UInt32(rpcPayload.count & 0x7FFF_FFFF)
        var be = header.bigEndian
        withUnsafeBytes(of: &be) { frame.append(contentsOf: $0) }
        frame.append(rpcPayload)
        return frame
    }
}
