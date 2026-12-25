import Foundation

/// Reads bounded head and tail byte slices via throwing `FileHandle` calls
/// without `mmap` (`.mappedIfSafe`) or whole-file loads. Unplugging a USB drive
/// surfaces a catchable POSIX error instead of an uncatchable `SIGBUS`, and
/// multi-GB files on `/Volumes/<SMB>` never allocate full-file heap buffers.
enum BoundedLocalTagSliceReader {
    static let baselineHeadBytes = 256 * 1_024
    static let maximumHeadBytes = 16 * 1_024 * 1_024
    static let maximumTailBytes = 128 * 1_024
    static let maximumDSFTailTagBytes = 4 * 1_024 * 1_024

    struct Slices: Sendable, Equatable {
        let head: Data
        let tail: Data?
        let fileSize: Int64
    }

    static func readSlices(
        from url: URL,
        baselineHeadLimit: Int = baselineHeadBytes,
        maxHeadLimit: Int = maximumHeadBytes,
        tailLimit: Int = maximumTailBytes
    ) -> Slices? {
        guard url.isFileURL,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        guard let rawEnd = try? handle.seekToEnd(),
              rawEnd > 0 else {
            return nil
        }
        let fileSize = Int64(clamping: rawEnd)
        do {
            try handle.seek(toOffset: 0)
            let initialCount = Int(min(fileSize, Int64(max(10, baselineHeadLimit))))
            guard var head = try handle.read(upToCount: initialCount),
                  !head.isEmpty else {
                return nil
            }
            if let declaredID3 = declaredID3HeaderTotalBytes(in: head),
               declaredID3 > head.count {
                let targetHead = Int(min(fileSize, Int64(min(declaredID3, maxHeadLimit))))
                let remaining = targetHead - head.count
                if remaining > 0,
                   let extra = try handle.read(upToCount: remaining),
                   !extra.isEmpty {
                    head.append(extra)
                }
            }
            if Int64(head.count) >= fileSize || tailLimit <= 0 {
                return Slices(head: head, tail: nil, fileSize: fileSize)
            }
            if let dsfOffset = declaredDSFMetadataOffset(in: head, fileSize: fileSize),
               dsfOffset >= Int64(head.count) {
                let dsfLength = Int(min(fileSize - dsfOffset, Int64(maximumDSFTailTagBytes)))
                if dsfLength > 0 {
                    try handle.seek(toOffset: UInt64(dsfOffset))
                    let dsfTail = try handle.read(upToCount: dsfLength)
                    return Slices(head: head, tail: dsfTail, fileSize: fileSize)
                }
            }
            let tailStart = max(Int64(head.count), fileSize - Int64(tailLimit))
            let bytesToRead = Int(min(Int64(tailLimit), fileSize - tailStart))
            guard bytesToRead > 0 else {
                return Slices(head: head, tail: nil, fileSize: fileSize)
            }
            try handle.seek(toOffset: UInt64(tailStart))
            let tail = try handle.read(upToCount: bytesToRead)
            return Slices(head: head, tail: tail?.isEmpty == false ? tail : nil, fileSize: fileSize)
        } catch {
            return nil
        }
    }

    static func declaredID3HeaderTotalBytes(in prefix: Data) -> Int? {
        guard prefix.count >= 10 else { return nil }
        let base = prefix.startIndex
        guard prefix[base] == 0x49,
              prefix[base + 1] == 0x44,
              prefix[base + 2] == 0x33,
              prefix[base + 3] < 0xFF,
              prefix[base + 4] < 0xFF else {
            return nil
        }
        let flags = prefix[base + 5]
        let b6 = prefix[base + 6]
        let b7 = prefix[base + 7]
        let b8 = prefix[base + 8]
        let b9 = prefix[base + 9]
        guard b6 < 0x80, b7 < 0x80, b8 < 0x80, b9 < 0x80 else {
            return nil
        }
        let payload = (Int(b6) << 21) | (Int(b7) << 14) | (Int(b8) << 7) | Int(b9)
        let footer = (flags & 0x10) != 0 ? 10 : 0
        return 10 + payload + footer
    }

    private static func declaredDSFMetadataOffset(in prefix: Data, fileSize: Int64) -> Int64? {
        guard prefix.count >= 28 else { return nil }
        let base = prefix.startIndex
        guard prefix[base] == 0x44,
              prefix[base + 1] == 0x53,
              prefix[base + 2] == 0x44,
              prefix[base + 3] == 0x20 else {
            return nil
        }
        var rawOffset: UInt64 = 0
        for index in 0..<8 {
            rawOffset |= UInt64(prefix[base + 20 + index]) << UInt64(index * 8)
        }
        guard rawOffset >= 28, rawOffset < UInt64(fileSize) else { return nil }
        return Int64(rawOffset)
    }
}
