import Foundation

/// RFC 4251 SSH binary wire format encoder (big-endian).
public struct SSHWriter: Sendable {
    public private(set) var data: Data

    public init(capacity: Int = 256) {
        self.data = Data()
        self.data.reserveCapacity(capacity)
    }

    public var count: Int { data.count }

    public mutating func writeByte(_ value: UInt8) {
        data.append(value)
    }

    public mutating func writeBool(_ value: Bool) {
        data.append(value ? 1 : 0)
    }

    public mutating func writeUInt32(_ value: UInt32) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    public mutating func writeUInt64(_ value: UInt64) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    public mutating func writeRawBytes(_ bytes: Data) {
        data.append(bytes)
    }

    public mutating func writeRawSlice(_ slice: Data.SubSequence) {
        data.append(contentsOf: slice)
    }

    /// RFC 4251 `string` (4-byte length prefix + raw bytes).
    public mutating func writeDataString(_ bytes: Data) {
        writeUInt32(UInt32(bytes.count))
        data.append(bytes)
    }

    public mutating func writeDataSliceString(_ bytes: Data.SubSequence) {
        writeUInt32(UInt32(bytes.count))
        data.append(contentsOf: bytes)
    }

    /// RFC 4251 UTF-8 `string`.
    public mutating func writeString(_ string: String) {
        let utf8 = Data(string.utf8)
        writeDataString(utf8)
    }

    /// RFC 4251 `name-list` (comma-separated ASCII algorithm identifiers).
    public mutating func writeNameList(_ names: [String]) {
        writeString(names.joined(separator: ","))
    }

    /// RFC 4251 §5 non-negative `mpint` from unsigned big-endian magnitude bytes.
    public mutating func writeMPInt(_ unsignedBigEndian: Data) {
        let trimmed = unsignedBigEndian.drop(while: { $0 == 0 })
        if trimmed.isEmpty {
            writeUInt32(0)
            return
        }
        if let first = trimmed.first, (first & 0x80) != 0 {
            writeUInt32(UInt32(trimmed.count + 1))
            data.append(0x00)
            data.append(contentsOf: trimmed)
        } else {
            writeUInt32(UInt32(trimmed.count))
            data.append(contentsOf: trimmed)
        }
    }
}

/// RFC 4251 bounds-checked SSH binary wire format decoder (big-endian).
public struct SSHReader: Sendable {
    private let buffer: Data
    public private(set) var offset: Int

    public init(data: Data) {
        self.buffer = data
        self.offset = data.startIndex
    }

    public var remaining: Int {
        max(0, buffer.endIndex - offset)
    }

    public var isAtEnd: Bool {
        offset >= buffer.endIndex
    }

    public mutating func readByte() throws -> UInt8 {
        guard remaining >= 1 else {
            throw SFTPError.protocolError("Unexpected EOF reading SSH byte")
        }
        let b = buffer[offset]
        offset += 1
        return b
    }

    public mutating func readBool() throws -> Bool {
        try readByte() != 0
    }

    public mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else {
            throw SFTPError.protocolError("Unexpected EOF reading SSH uint32")
        }
        let b0 = UInt32(buffer[offset])
        let b1 = UInt32(buffer[offset + 1])
        let b2 = UInt32(buffer[offset + 2])
        let b3 = UInt32(buffer[offset + 3])
        offset += 4
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    public mutating func readUInt64() throws -> UInt64 {
        let hi = UInt64(try readUInt32())
        let lo = UInt64(try readUInt32())
        return (hi << 32) | lo
    }

    public mutating func readFixedBytes(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else {
            throw SFTPError.protocolError("Unexpected EOF reading \(count) fixed SSH bytes (remaining \(remaining))")
        }
        let sub = buffer.subdata(in: offset..<(offset + count))
        offset += count
        return sub
    }

    public mutating func readRemainingBytes() -> Data {
        guard remaining > 0 else { return Data() }
        let sub = buffer.subdata(in: offset..<buffer.endIndex)
        offset = buffer.endIndex
        return sub
    }

    public mutating func readDataString(maxLength: Int = 16_777_216) throws -> Data {
        let len = Int(try readUInt32())
        guard len >= 0, len <= maxLength else {
            throw SFTPError.protocolError("SSH string length \(len) exceeds limit \(maxLength)")
        }
        return try readFixedBytes(len)
    }

    public mutating func readString(maxLength: Int = 1_048_576) throws -> String {
        let bytes = try readDataString(maxLength: maxLength)
        return String(decoding: bytes, as: UTF8.self)
    }

    public mutating func readNameList() throws -> [String] {
        let raw = try readString(maxLength: 65_536)
        guard !raw.isEmpty else { return [] }
        return raw.split(separator: ",").map(String.init)
    }

    /// Reads an unsigned big-endian `mpint`, stripping any leading 0x00 sign byte.
    public mutating func readPositiveMPInt(maxLength: Int = 4096) throws -> Data {
        let raw = try readDataString(maxLength: maxLength)
        if raw.isEmpty {
            return Data()
        }
        if let first = raw.first, (first & 0x80) != 0 {
            throw SFTPError.protocolError("Negative SSH mpint not allowed")
        }
        let stripped = raw.drop(while: { $0 == 0 })
        return Data(stripped)
    }
}
