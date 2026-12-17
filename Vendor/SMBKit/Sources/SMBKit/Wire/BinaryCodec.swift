import Foundation

/// Windows FILETIME epoch delta: seconds between 1601-01-01T00:00:00Z and 1970-01-01T00:00:00Z.
private let windowsEpochDeltaTicks: UInt64 = 116_444_736_000_000_000
private let filetimeTicksPerSecond: Double = 10_000_000.0

public enum WindowsFileTime {
    public static func toDate(_ filetime: UInt64) -> Date {
        guard filetime > windowsEpochDeltaTicks else {
            return Date(timeIntervalSince1970: 0)
        }
        let unixTicks = filetime - windowsEpochDeltaTicks
        return Date(timeIntervalSince1970: Double(unixTicks) / filetimeTicksPerSecond)
    }

    public static func fromDate(_ date: Date) -> UInt64 {
        let secs = date.timeIntervalSince1970
        guard secs > 0 else { return 0 }
        return windowsEpochDeltaTicks &+ UInt64(secs * filetimeTicksPerSecond)
    }
}

/// Bounds-checked Little-Endian binary decoder with zero unaligned pointer dereferences.
public struct BinaryReader: Sendable {
    public let data: Data
    public private(set) var offset: Int

    public init(_ data: Data, offset: Int = 0) {
        self.data = data
        self.offset = offset
    }

    public var remainingCount: Int {
        max(0, data.count - offset)
    }

    public mutating func seek(to newOffset: Int) throws {
        guard newOffset >= 0 && newOffset <= data.count else {
            throw SMBError.malformedPacket("Seek offset \(newOffset) out of bounds (\(data.count))")
        }
        offset = newOffset
    }

    public mutating func skip(_ count: Int) throws {
        try seek(to: offset + count)
    }

    public mutating func readUInt8() throws -> UInt8 {
        guard offset + 1 <= data.count else {
            throw SMBError.malformedPacket("Unexpected EOF reading UInt8 at \(offset)/\(data.count)")
        }
        let b = data[data.startIndex + offset]
        offset += 1
        return b
    }

    public mutating func readUInt16LE() throws -> UInt16 {
        guard offset + 2 <= data.count else {
            throw SMBError.malformedPacket("Unexpected EOF reading UInt16 at \(offset)/\(data.count)")
        }
        let base = data.startIndex + offset
        let v = UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
        offset += 2
        return v
    }

    public mutating func readUInt32LE() throws -> UInt32 {
        guard offset + 4 <= data.count else {
            throw SMBError.malformedPacket("Unexpected EOF reading UInt32 at \(offset)/\(data.count)")
        }
        let base = data.startIndex + offset
        let b0 = UInt32(data[base])
        let b1 = UInt32(data[base + 1]) << 8
        let b2 = UInt32(data[base + 2]) << 16
        let b3 = UInt32(data[base + 3]) << 24
        offset += 4
        return b0 | b1 | b2 | b3
    }

    public mutating func readUInt64LE() throws -> UInt64 {
        let lo = UInt64(try readUInt32LE())
        let hi = UInt64(try readUInt32LE())
        return lo | (hi << 32)
    }

    public mutating func readBytes(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.count else {
            throw SMBError.malformedPacket("Unexpected EOF reading \(count) bytes at \(offset)/\(data.count)")
        }
        let start = data.startIndex + offset
        offset += count
        return Data(data[start..<(start + count)])
    }

    public mutating func readUUID() throws -> UUID {
        let b = try readBytes(16)
        let bytes = Array(b)
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    public mutating func readUTF16LEString(byteCount: Int) throws -> String {
        guard byteCount > 0 else { return "" }
        let raw = try readBytes(byteCount)
        var str = String(data: raw, encoding: .utf16LittleEndian) ?? ""
        while str.last == "\0" {
            str.removeLast()
        }
        return str
    }

    public func slice(at relativeOffset: Int, length: Int) throws -> Data {
        guard relativeOffset >= 0, length >= 0, relativeOffset + length <= data.count else {
            throw SMBError.malformedPacket("Slice [\(relativeOffset)..<+\(length)] exceeds packet size \(data.count)")
        }
        let start = data.startIndex + relativeOffset
        return Data(data[start..<(start + length)])
    }
}

/// Little-Endian binary packet builder.
public struct BinaryWriter: Sendable {
    public private(set) var data: Data

    public init(capacity: Int = 128) {
        self.data = Data()
        self.data.reserveCapacity(capacity)
    }

    public var count: Int { data.count }

    public mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    public mutating func writeUInt16LE(_ value: UInt16) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    public mutating func writeUInt32LE(_ value: UInt32) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    public mutating func writeUInt64LE(_ value: UInt64) {
        writeUInt32LE(UInt32(truncatingIfNeeded: value))
        writeUInt32LE(UInt32(truncatingIfNeeded: value >> 32))
    }

    public mutating func writeUInt32BE(_ value: UInt32) {
        data.append(UInt8(truncatingIfNeeded: value >> 24))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    public mutating func writeBytes(_ bytes: Data) {
        data.append(bytes)
    }

    public mutating func writeBytes(_ bytes: [UInt8]) {
        data.append(contentsOf: bytes)
    }

    public mutating func writeZeros(_ count: Int) {
        if count > 0 {
            data.append(Data(count: count))
        }
    }

    public mutating func align(to alignment: Int) {
        guard alignment > 1 else { return }
        let rem = data.count % alignment
        if rem != 0 {
            writeZeros(alignment - rem)
        }
    }

    public mutating func writeUUID(_ uuid: UUID) {
        let u = uuid.uuid
        writeBytes([
            u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7,
            u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15
        ])
    }

    public mutating func writeUTF16LE(_ string: String) -> Int {
        let encoded = string.data(using: .utf16LittleEndian) ?? Data()
        data.append(encoded)
        return encoded.count
    }

    public mutating func patchUInt16LE(at position: Int, value: UInt16) {
        data[position] = UInt8(truncatingIfNeeded: value)
        data[position + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }

    public mutating func patchUInt32LE(at position: Int, value: UInt32) {
        data[position] = UInt8(truncatingIfNeeded: value)
        data[position + 1] = UInt8(truncatingIfNeeded: value >> 8)
        data[position + 2] = UInt8(truncatingIfNeeded: value >> 16)
        data[position + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }
}
