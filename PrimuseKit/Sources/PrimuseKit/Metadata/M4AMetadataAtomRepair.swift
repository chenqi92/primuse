import Foundation

/// SFBAudioEngine 写回 M4A 时的毛病,写完后原地修掉:
/// - 0.12.1 把专辑写成 `©ALB`(大写)而不是标准的 `©alb`,旧的 `©alb` 原样留着。0.14.0 起写 `©alb`,
///   但那时写过的文件里还留着 `©ALB`,它是那次保存要写的专辑 → 这次保存没改专辑时,`©ALB` 改名为
///   `©alb`、旧的 `©alb` 去掉,`©ALB` 是空的(专辑被清空)时两者都去掉;这次改了专辑,刚写的 `©alb`
///   就是准的,`©ALB` 去掉。
/// - 没填的字段写成空条目、没封面时写一个空 `covr` 盒子。
/// AVFoundation 在条目列表(`ilst`)里遇到空盒子或 `free` 盒子就不往下读,系统和其它播放器会看不到任何标签,
/// 所以这些条目要真的从列表里拿掉:省下的字节并成紧跟在列表后面的一个 `free` 填充盒(在 `ilst` 外面、
/// 仍在 `meta` 里),`meta` 及其上层的长度都不变,文件里别处的偏移一概不用改。
public enum M4AMetadataAtomRepair {
    /// 一处原地改写:从 `offset` 起用等长的 `bytes` 覆盖。
    public struct Rewrite: Equatable, Sendable {
        public var offset: Int
        public var bytes: Data
    }

    public struct Result: Equatable, Sendable {
        public var data: Data
        public var rewrites: [Rewrite]
        public var renamedAlbumItems: Int
        public var removedItems: Int

        public var changed: Bool { !rewrites.isEmpty }
    }

    static let upperAlbum: UInt32 = 0xA9_41_4C_42   // ©ALB
    static let album: UInt32 = 0xA9_61_6C_62        // ©alb
    static let free: UInt32 = 0x66_72_65_65         // free
    static let skip: UInt32 = 0x73_6B_69_70         // skip
    private static let moov: UInt32 = 0x6D_6F_6F_76
    private static let udta: UInt32 = 0x75_64_74_61
    private static let meta: UInt32 = 0x6D_65_74_61
    private static let ilst: UInt32 = 0x69_6C_73_74
    private static let dataAtom: UInt32 = 0x64_61_74_61
    private static let maxInspectableBoxBytes = 64 * 1024 * 1024
    private static let maxMergedPaddingBytes = 32 * 1024 * 1024
    public static let defaultStreamChunkSize = 512 * 1024

    private struct Plan {
        let rewrites: [Rewrite]
        let renamedAlbumItems: Int
        let removedItems: Int
    }

    private struct Atom {
        let type: UInt32
        let start: Int
        let header: Int
        let payload: Range<Int>
    }

    private struct FileAtom {
        let type: UInt32
        let start: UInt64
        let header: Int
        let payload: Range<UInt64>
    }

    /// 要改写的区段;找不到 moov/…/ilst 时返回 nil(不是 M4A 或者没有 iTunes 标签块)。
    /// `albumWasWritten`:这次保存写了专辑,`©alb` 为准。
    /// 纯只读扫描,不复制或触发 `data` 的写时拷贝。
    public static func rewrites(in data: Data, albumWasWritten: Bool = false) -> [Rewrite]? {
        plan(in: data, albumWasWritten: albumWasWritten)?.rewrites
    }

    /// 通过 `FileHandle` 只走容器盒子头定位 `moov/.../ilst`,跳过 `mdat` 不整文件映射也不拷贝堆内存。
    public static func rewrites(inFileAt url: URL, albumWasWritten: Bool = false) throws -> [Rewrite]? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try plan(in: handle, albumWasWritten: albumWasWritten)?.rewrites
    }

    /// 流式按块把修补后的 M4A 写入临时文件再原子替换原文件,峰值内存保持 O(chunkSize)。
    @discardableResult
    public static func repairFile(
        at url: URL,
        albumWasWritten: Bool = false,
        chunkSize: Int = defaultStreamChunkSize
    ) throws -> Bool {
        guard let planned = try rewrites(inFileAt: url, albumWasWritten: albumWasWritten),
              !planned.isEmpty else {
            return false
        }
        try applyRewrites(planned, toFileAt: url, chunkSize: max(64 * 1024, chunkSize))
        return true
    }

    public static func repaired(_ input: Data, albumWasWritten: Bool = false) -> Result? {
        guard let planned = plan(in: input, albumWasWritten: albumWasWritten) else { return nil }
        guard !planned.rewrites.isEmpty else {
            return Result(
                data: input,
                rewrites: [],
                renamedAlbumItems: planned.renamedAlbumItems,
                removedItems: planned.removedItems
            )
        }
        var data = Data(input)
        for rewrite in planned.rewrites {
            let end = rewrite.offset + rewrite.bytes.count
            guard rewrite.offset >= data.startIndex, end <= data.endIndex else { continue }
            data.replaceSubrange(rewrite.offset..<end, with: rewrite.bytes)
        }
        return Result(
            data: data,
            rewrites: planned.rewrites,
            renamedAlbumItems: planned.renamedAlbumItems,
            removedItems: planned.removedItems
        )
    }

    private static func plan(in data: Data, albumWasWritten: Bool) -> Plan? {
        let metas = metaChildLists(in: data)
        guard metas.contains(where: { children in children.contains { $0.type == ilst } }) else { return nil }
        var rewrites: [Rewrite] = []
        var renamed = 0
        var removed = 0

        for children in metas {
            for (index, list) in children.enumerated() where list.type == ilst && list.header == 8 {
                let next = (index + 1 < children.count) ? children[index + 1] : nil
                guard let edit = computeItemListRewrite(
                    in: data,
                    payloadRange: list.payload,
                    listStart: list.start,
                    listEnd: list.payload.upperBound,
                    nextSibling: next.map { ($0.type, $0.header, $0.start, $0.payload.upperBound - $0.start) },
                    albumWasWritten: albumWasWritten
                ) else { continue }
                rewrites.append(edit.rewrite)
                renamed += edit.renamed
                removed += edit.removed
            }
        }
        return Plan(rewrites: rewrites, renamedAlbumItems: renamed, removedItems: removed)
    }

    private static func plan(in handle: FileHandle, albumWasWritten: Bool) throws -> Plan? {
        let fileSize = try handle.seekToEnd()
        let metas = try metaChildLists(in: handle, fileSize: fileSize)
        guard metas.contains(where: { children in children.contains { $0.type == ilst } }) else { return nil }
        var rewrites: [Rewrite] = []
        var renamed = 0
        var removed = 0

        for children in metas {
            for (index, list) in children.enumerated() where list.type == ilst && list.header == 8 {
                let payloadByteCount = list.payload.upperBound - list.payload.lowerBound
                guard payloadByteCount <= UInt64(maxInspectableBoxBytes),
                      let payloadLength = Int(exactly: payloadByteCount),
                      let listStart = Int(exactly: list.start),
                      let listEnd = Int(exactly: list.payload.upperBound) else { continue }
                try handle.seek(toOffset: list.payload.lowerBound)
                let payload = try handle.read(upToCount: payloadLength) ?? Data()
                guard payload.count == payloadLength else { continue }

                var nextSibling: (type: UInt32, header: Int, start: Int, size: Int)?
                if index + 1 < children.count {
                    let next = children[index + 1]
                    if let nextStart = Int(exactly: next.start),
                       let nextSize = Int(exactly: next.payload.upperBound - next.start) {
                        nextSibling = (next.type, next.header, nextStart, nextSize)
                    }
                }
                guard let edit = computeItemListRewrite(
                    in: payload,
                    payloadRange: payload.startIndex..<payload.endIndex,
                    listStart: listStart,
                    listEnd: listEnd,
                    nextSibling: nextSibling,
                    albumWasWritten: albumWasWritten
                ) else { continue }
                rewrites.append(edit.rewrite)
                renamed += edit.renamed
                removed += edit.removed
            }
        }
        return Plan(rewrites: rewrites, renamedAlbumItems: renamed, removedItems: removed)
    }

    private static func computeItemListRewrite(
        in source: Data,
        payloadRange: Range<Int>,
        listStart: Int,
        listEnd: Int,
        nextSibling: (type: UInt32, header: Int, start: Int, size: Int)?,
        albumWasWritten: Bool
    ) -> (rewrite: Rewrite, renamed: Int, removed: Int)? {
        let items = atoms(in: source, range: payloadRange)
        let upperAlbums = items.filter { $0.type == upperAlbum }
        let adoptsUpperAlbum = !albumWasWritten && !upperAlbums.isEmpty
        let hasNewAlbumValue = adoptsUpperAlbum
            && upperAlbums.contains { !isEmptyItem($0, in: source) }
        var kept = Data()
        var removedBytes = 0
        var renamed = 0
        var removed = 0
        for item in items {
            let bytes = source[item.start..<item.payload.upperBound]
            switch item.type {
            case album where adoptsUpperAlbum:
                removedBytes += bytes.count
                removed += 1
            case upperAlbum:
                if hasNewAlbumValue, !isEmptyItem(item, in: source) {
                    var renamedItem = Data(bytes)
                    renamedItem.replaceSubrange(4..<8, with: fourCC(album))
                    kept.append(renamedItem)
                    renamed += 1
                } else {
                    removedBytes += bytes.count
                    removed += 1
                }
            case free, skip:
                removedBytes += bytes.count
                removed += 1
            default:
                if isEmptyItem(item, in: source) {
                    removedBytes += bytes.count
                    removed += 1
                } else {
                    kept.append(bytes)
                }
            }
        }
        let renamedHere = items.contains { $0.type == upperAlbum } && hasNewAlbumValue
        guard removedBytes > 0 || renamedHere else { return nil }

        // 新的 ilst + 填充;紧跟着的若本来就是 free,并进同一个填充盒。
        var regionEnd = listEnd
        var padding = removedBytes
        if let next = nextSibling,
           (next.type == free || next.type == skip),
           next.header == 8,
           next.start == regionEnd,
           next.size <= maxMergedPaddingBytes {
            padding += next.size
            regionEnd += next.size
        }
        var region = Data()
        region.append(sizeBytes(8 + kept.count))
        region.append(fourCC(ilst))
        region.append(kept)
        if padding > 0 {
            // 被删的条目每个至少 8 字节,所以填充放得下一个盒子头。
            guard padding >= 8 else { return nil }
            region.append(sizeBytes(padding))
            region.append(fourCC(free))
            region.append(Data(repeating: 0, count: padding - 8))
        }
        guard region.count == regionEnd - listStart else { return nil }
        return (Rewrite(offset: listStart, bytes: region), renamed, removed)
    }

    private static func applyRewrites(_ rewrites: [Rewrite], toFileAt url: URL, chunkSize: Int) throws {
        let sorted = rewrites.sorted { $0.offset < $1.offset }
        let input = try FileHandle(forReadingFrom: url)
        let fileSize = try input.seekToEnd()
        var previousEnd: UInt64 = 0
        for rewrite in sorted {
            guard rewrite.offset >= 0 else {
                try? input.close()
                throw CocoaError(.fileWriteUnknown)
            }
            let start = UInt64(rewrite.offset)
            let end = start + UInt64(rewrite.bytes.count)
            guard start >= previousEnd, end <= fileSize else {
                try? input.close()
                throw CocoaError(.fileWriteUnknown)
            }
            previousEnd = end
        }

        let fm = FileManager.default
        let tempName = ".primuse-m4a-repair-\(UUID().uuidString)"
        let ext = url.pathExtension
        let candidates = [
            url.deletingLastPathComponent().appendingPathComponent(tempName).appendingPathExtension(ext),
            fm.temporaryDirectory.appendingPathComponent(tempName).appendingPathExtension(ext),
        ]
        var temporaryURL: URL?
        for candidate in candidates {
            if fm.createFile(atPath: candidate.path, contents: nil) {
                temporaryURL = candidate
                break
            }
        }
        guard let temporary = temporaryURL else {
            try? input.close()
            try applyRewritesInPlace(sorted, toFileAt: url)
            return
        }

        var replaced = false
        defer {
            if !replaced { try? fm.removeItem(at: temporary) }
        }
        do {
            do {
                let output = try FileHandle(forWritingTo: temporary)
                defer { try? output.close() }
                var cursor: UInt64 = 0
                for rewrite in sorted {
                    let start = UInt64(rewrite.offset)
                    if cursor < start {
                        try copyRange(from: input, to: output, start: cursor, count: start - cursor, chunkSize: chunkSize)
                    }
                    try output.write(contentsOf: rewrite.bytes)
                    cursor = start + UInt64(rewrite.bytes.count)
                }
                if cursor < fileSize {
                    try copyRange(from: input, to: output, start: cursor, count: fileSize - cursor, chunkSize: chunkSize)
                }
                try output.synchronize()
            }
            try input.close()
            do {
                _ = try fm.replaceItemAt(url, withItemAt: temporary)
                replaced = true
            } catch {
                // On volumes/security-scoped single files where atomic directory replace is disallowed,
                // apply the equal-length rewrites directly while EmbeddedWriteBackup holds the backup.
                try applyRewritesInPlace(sorted, toFileAt: url)
            }
        } catch {
            try? input.close()
            throw error
        }
    }

    private static func applyRewritesInPlace(_ rewrites: [Rewrite], toFileAt url: URL) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        for rewrite in rewrites {
            try handle.seek(toOffset: UInt64(rewrite.offset))
            try handle.write(contentsOf: rewrite.bytes)
        }
        try handle.synchronize()
    }

    private static func copyRange(
        from input: FileHandle,
        to output: FileHandle,
        start: UInt64,
        count: UInt64,
        chunkSize: Int
    ) throws {
        try input.seek(toOffset: start)
        var remaining = count
        while remaining > 0 {
            let step = Int(min(UInt64(chunkSize), remaining))
            let written: Int = try autoreleasepool {
                guard let bytes = try input.read(upToCount: step), !bytes.isEmpty else {
                    throw CocoaError(.fileReadUnknown)
                }
                try output.write(contentsOf: bytes)
                return bytes.count
            }
            remaining -= UInt64(written)
        }
    }

    /// 条目里没有 `data`,或者每个 `data` 都只有类型和区域字段、没有内容。
    private static func isEmptyItem(_ item: Atom, in data: Data) -> Bool {
        let children = atoms(in: data, range: item.payload).filter { $0.type == dataAtom }
        return children.allSatisfy { $0.payload.count <= 8 }
    }

    /// 每个 iTunes `meta` 盒子的子盒子列表(跳过 meta 自己的版本/标志 4 字节)。
    private static func metaChildLists(in data: Data) -> [[Atom]] {
        var result: [[Atom]] = []
        for top in atoms(in: data, range: data.startIndex..<data.endIndex) where top.type == moov {
            var metas: [Atom] = []
            for child in atoms(in: data, range: top.payload) {
                if child.type == meta {
                    metas.append(child)
                } else if child.type == udta {
                    metas += atoms(in: data, range: child.payload).filter { $0.type == meta }
                }
            }
            for metaAtom in metas where metaAtom.payload.count >= 4 {
                result.append(atoms(in: data, range: (metaAtom.payload.lowerBound + 4)..<metaAtom.payload.upperBound))
            }
        }
        return result
    }

    private static func metaChildLists(in handle: FileHandle, fileSize: UInt64) throws -> [[FileAtom]] {
        var result: [[FileAtom]] = []
        for top in try fileAtoms(in: handle, range: 0..<fileSize) where top.type == moov {
            var metas: [FileAtom] = []
            for child in try fileAtoms(in: handle, range: top.payload) {
                if child.type == meta {
                    metas.append(child)
                } else if child.type == udta {
                    metas += try fileAtoms(in: handle, range: child.payload).filter { $0.type == meta }
                }
            }
            for metaAtom in metas where metaAtom.payload.upperBound - metaAtom.payload.lowerBound >= 4 {
                result.append(try fileAtoms(in: handle, range: (metaAtom.payload.lowerBound + 4)..<metaAtom.payload.upperBound))
            }
        }
        return result
    }

    private static func fileAtoms(in handle: FileHandle, range: Range<UInt64>) throws -> [FileAtom] {
        var result: [FileAtom] = []
        var cursor = range.lowerBound
        while cursor + 8 <= range.upperBound {
            try handle.seek(toOffset: cursor)
            guard let headerData = try handle.read(upToCount: 8), headerData.count == 8,
                  let size32 = readUInt32(headerData, at: headerData.startIndex),
                  let type = readUInt32(headerData, at: headerData.startIndex + 4) else { break }
            var header = 8
            var size = UInt64(size32)
            if size32 == 1 {
                guard cursor + 16 <= range.upperBound,
                      let extData = try handle.read(upToCount: 8), extData.count == 8,
                      let high = readUInt32(extData, at: extData.startIndex),
                      let low = readUInt32(extData, at: extData.startIndex + 4) else { break }
                size = (UInt64(high) << 32) | UInt64(low)
                header = 16
            } else if size32 == 0 {
                size = range.upperBound - cursor
            }
            guard size >= UInt64(header), size <= range.upperBound - cursor else { break }
            let end = cursor + size
            result.append(FileAtom(type: type, start: cursor, header: header, payload: (cursor + UInt64(header))..<end))
            cursor = end
        }
        return result
    }

    private static func atoms(in data: Data, range: Range<Int>) -> [Atom] {
        var result: [Atom] = []
        var cursor = range.lowerBound
        while cursor + 8 <= range.upperBound {
            guard let size32 = readUInt32(data, at: cursor),
                  let type = readUInt32(data, at: cursor + 4) else { break }
            var header = 8
            var size = Int(size32)
            if size32 == 1 {
                guard cursor + 16 <= range.upperBound,
                      let high = readUInt32(data, at: cursor + 8),
                      let low = readUInt32(data, at: cursor + 12) else { break }
                let large = (UInt64(high) << 32) | UInt64(low)
                guard large <= UInt64(Int.max) else { break }
                size = Int(large)
                header = 16
            } else if size32 == 0 {
                size = range.upperBound - cursor
            }
            guard size >= header, cursor + size <= range.upperBound else { break }
            result.append(Atom(type: type, start: cursor, header: header, payload: (cursor + header)..<(cursor + size)))
            cursor += size
        }
        return result
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= data.startIndex, offset + 4 <= data.endIndex else { return nil }
        return data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func sizeBytes(_ size: Int) -> Data {
        let value = UInt32(size)
        return Data([UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }

    private static func fourCC(_ type: UInt32) -> Data {
        Data([UInt8(type >> 24 & 0xFF), UInt8(type >> 16 & 0xFF), UInt8(type >> 8 & 0xFF), UInt8(type & 0xFF)])
    }
}
