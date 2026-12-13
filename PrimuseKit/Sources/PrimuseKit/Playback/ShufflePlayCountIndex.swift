import Foundation

/// 随机顺序计算会同步、乱序地按 id 读取次数。快照只在当前进程使用，映射后立即删除临时文件。
/// 每条记录为 Int64 次数和 UTF-8 id，文件末尾是各记录的起止偏移，按 SQLite BINARY 顺序二分。
public struct ShufflePlayCountIndex: Sendable {
    private let data: Data
    private let offsetsStart: Int
    public let count: Int

    public subscript(id: String) -> Int {
        data.withUnsafeBytes { bytes in
            var low = 0
            var high = count
            let key = id.utf8
            while low < high {
                let mid = (low + high) / 2
                let record = range(at: mid, in: bytes)
                let stored = bytes[record].dropFirst(8)
                if stored.elementsEqual(key) { return value(at: record.lowerBound, in: bytes) }
                if stored.lexicographicallyPrecedes(key) { low = mid + 1 } else { high = mid }
            }
            return 0
        }
    }

    func forEachPage(_ body: ([String: Int]) throws -> Void) throws {
        try data.withUnsafeBytes { bytes in
            var page: [String: Int] = [:]
            for position in 0..<count {
                let record = range(at: position, in: bytes)
                let id = String(decoding: bytes[record].dropFirst(8), as: UTF8.self)
                page[id] = value(at: record.lowerBound, in: bytes)
                if page.count >= 512 {
                    try body(page)
                    page.removeAll(keepingCapacity: true)
                }
            }
            if !page.isEmpty { try body(page) }
        }
    }

    private func value(at offset: Int, in bytes: UnsafeRawBufferPointer) -> Int {
        Int(bytes.loadUnaligned(fromByteOffset: offset, as: Int64.self))
    }

    private func range(at index: Int, in bytes: UnsafeRawBufferPointer) -> Range<Int> {
        let offset = offsetsStart + index * 8
        return value(at: offset, in: bytes)..<value(at: offset + 8, in: bytes)
    }

    /// 写入阶段只保留数字偏移和当前批。锁保护文件位置以及最后一个 id，便于从不同执行器追加与收尾。
    public final class Builder: @unchecked Sendable {
        private let lock = NSLock()
        private let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        private var writer: FileHandle?
        private var offsets: ContiguousArray<Int64> = [0]
        private var lastID: String?

        public init() throws {
            guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            writer = try FileHandle(forWritingTo: file)
        }

        deinit {
            try? writer?.close()
            try? FileManager.default.removeItem(at: file)
        }

        public func append(_ counts: [String: Int]) throws {
            try lock.withLock {
                guard let writer, let base = offsets.last else { throw CocoaError(.fileWriteUnknown) }
                var page = Data()
                for (id, count) in counts.sorted(by: { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }) {
                    if let lastID, !lastID.utf8.lexicographicallyPrecedes(id.utf8) {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    withUnsafeBytes(of: Int64(count)) { page.append(contentsOf: $0) }
                    page.append(contentsOf: id.utf8)
                    offsets.append(base + Int64(page.count))
                    lastID = id
                }
                try writer.write(contentsOf: page)
            }
        }

        public func finish() throws -> ShufflePlayCountIndex {
            try lock.withLock {
                guard let writer, let base = offsets.last else { throw CocoaError(.fileWriteUnknown) }
                try offsets.withUnsafeBufferPointer { buffer in
                    try writer.write(contentsOf: UnsafeRawBufferPointer(buffer))
                }
                try writer.close()
                self.writer = nil
                let data = try Data(contentsOf: file, options: .alwaysMapped)
                guard data.count == Int(base) + offsets.count * 8 else { throw CocoaError(.fileReadCorruptFile) }
                try FileManager.default.removeItem(at: file)
                return ShufflePlayCountIndex(data: data, offsetsStart: Int(base), count: offsets.count - 1)
            }
        }
    }
}
