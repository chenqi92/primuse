import Foundation

/// RFC 4506 External Data Representation (XDR) 4-byte aligned big-endian encoder.
public struct XDRWriter: Sendable {
    public private(set) var data: Data

    public init(capacity: Int = 256) {
        self.data = Data()
        self.data.reserveCapacity(capacity)
    }

    public mutating func writeUInt32(_ value: UInt32) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    public mutating func writeInt32(_ value: Int32) {
        writeUInt32(UInt32(bitPattern: value))
    }

    public mutating func writeUInt64(_ value: UInt64) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    public mutating func writeInt64(_ value: Int64) {
        writeUInt64(UInt64(bitPattern: value))
    }

    public mutating func writeBool(_ value: Bool) {
        writeUInt32(value ? 1 : 0)
    }

    public mutating func writeRawBytes(_ bytes: Data) {
        data.append(bytes)
    }

    /// Fixed-length XDR opaque bytes padded with zeros to a 4-byte boundary.
    public mutating func writeFixedOpaque(_ bytes: Data) {
        data.append(bytes)
        let pad = (4 - (bytes.count % 4)) % 4
        if pad > 0 {
            data.append(Data(repeating: 0, count: pad))
        }
    }

    /// Variable-length XDR opaque bytes (`uint32 length` + bytes + 4-byte zero padding).
    public mutating func writeOpaque(_ bytes: Data) {
        writeUInt32(UInt32(bytes.count))
        writeFixedOpaque(bytes)
    }

    public mutating func writeOpaqueSlice(_ bytes: Data.SubSequence) {
        writeUInt32(UInt32(bytes.count))
        data.append(contentsOf: bytes)
        let pad = (4 - (bytes.count % 4)) % 4
        if pad > 0 {
            data.append(Data(repeating: 0, count: pad))
        }
    }

    public mutating func writeString(_ string: String) {
        writeOpaque(Data(string.utf8))
    }

    public mutating func writeUInt32Array(_ values: [UInt32]) {
        writeUInt32(UInt32(values.count))
        for value in values {
            writeUInt32(value)
        }
    }
}

/// RFC 4506 External Data Representation (XDR) 4-byte aligned big-endian decoder.
public struct XDRReader: Sendable {
    private let buffer: Data
    public private(set) var offset: Int

    public init(data: Data) {
        self.buffer = data
        self.offset = 0
    }

    public var remainingCount: Int {
        max(0, buffer.count - offset)
    }

    public mutating func readUInt32() throws -> UInt32 {
        guard offset + 4 <= buffer.count else {
            throw NFSError.malformedPacket("XDR truncated reading uint32 at offset \(offset)/\(buffer.count)")
        }
        let s = buffer.startIndex + offset
        let v = (UInt32(buffer[s]) << 24)
            | (UInt32(buffer[s + 1]) << 16)
            | (UInt32(buffer[s + 2]) << 8)
            | UInt32(buffer[s + 3])
        offset += 4
        return v
    }

    public mutating func readInt32() throws -> Int32 {
        Int32(bitPattern: try readUInt32())
    }

    public mutating func readUInt64() throws -> UInt64 {
        let hi = UInt64(try readUInt32())
        let lo = UInt64(try readUInt32())
        return (hi << 32) | lo
    }

    public mutating func readInt64() throws -> Int64 {
        Int64(bitPattern: try readUInt64())
    }

    public mutating func readBool() throws -> Bool {
        let raw = try readUInt32()
        switch raw {
        case 0: return false
        case 1: return true
        default:
            throw NFSError.malformedPacket("Invalid XDR boolean value \(raw)")
        }
    }

    public mutating func readFixedOpaque(count: Int) throws -> Data {
        guard count >= 0 else {
            throw NFSError.malformedPacket("Negative XDR fixed opaque count \(count)")
        }
        let pad = (4 - (count % 4)) % 4
        guard offset + count + pad <= buffer.count else {
            throw NFSError.malformedPacket("XDR truncated reading \(count) bytes at offset \(offset)/\(buffer.count)")
        }
        let start = buffer.startIndex + offset
        let slice = Data(buffer[start..<(start + count)])
        offset += count + pad
        return slice
    }

    public mutating func readOpaque(maxLength: Int = 16 * 1024 * 1024) throws -> Data {
        let len = Int(try readUInt32())
        guard len >= 0, len <= maxLength else {
            throw NFSError.malformedPacket("XDR opaque length \(len) exceeds limit \(maxLength)")
        }
        return try readFixedOpaque(count: len)
    }

    public mutating func readString(maxLength: Int = 65_536) throws -> String {
        let bytes = try readOpaque(maxLength: maxLength)
        if let str = String(data: bytes, encoding: .utf8) {
            return str
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public mutating func readUInt32Array(maxElements: Int = 4096) throws -> [UInt32] {
        let count = Int(try readUInt32())
        guard count >= 0, count <= maxElements else {
            throw NFSError.malformedPacket("XDR array count \(count) exceeds limit \(maxElements)")
        }
        var result: [UInt32] = []
        result.reserveCapacity(count)
        for _ in 0..<count {
            result.append(try readUInt32())
        }
        return result
    }

    public mutating func skip(_ byteCount: Int) throws {
        guard byteCount >= 0, offset + byteCount <= buffer.count else {
            throw NFSError.malformedPacket("XDR skip(\(byteCount)) out of bounds at \(offset)/\(buffer.count)")
        }
        offset += byteCount
    }
}
