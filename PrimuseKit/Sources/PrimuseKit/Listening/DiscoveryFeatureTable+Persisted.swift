import Foundation

/// 落盘复用的特征表(R2):歌曲模型不在内存里时从曲库目录建的那份,写成映射文件之后放掉(退后台、内存告警)、
/// 甚至重新启动,只要来源与键都对得上就把文件映射回来,不再整库重建。
///
/// 文件头(与装着模型时那份同一个格式)里:
/// - 标记位置记「来源」:目录文件、这次导入、折叠用的语言与系统、App 版本合起来的那串字的 128 位摘要
///   (`persistedToken(for:)`);装着模型时那份记的是进程标记,永远对不上;
/// - 修订号位置记表的键(目录里只在表读的列、可见音乐的成员或先后变了时才动的那个修订号);
/// - 原本补零的那一段记格式标记、文件长度与文件头之后各字节的校验和。
/// 任何一项对不上、文件被截短或写坏,都不用(调用方重建,重建的那份原子地换掉它)。
extension DiscoveryFeatureTable {
    /// 落盘复用格式的标记("PDFTcat1",小端)。格式或各列的含义变了就换一个。
    static let persistedMarker: UInt64 = 0x3174_6163_5446_4450

    /// 来源那串字 → 文件头里的 16 字节标记(两遍不同起点的 FNV-1a 64,跨进程、跨版本稳定)。
    public static func persistedToken(for identity: String) -> UUID {
        func fnv(_ basis: UInt64) -> UInt64 {
            var hash = basis
            for byte in identity.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
            return hash
        }
        let first = fnv(0xCBF2_9CE4_8422_2325).littleEndian
        let second = fnv(0x8422_2325_CBF2_9CE4 ^ UInt64(identity.utf8.count)).littleEndian
        var bytes = [UInt8](repeating: 0, count: 16)
        withUnsafeBytes(of: first) { bytes.replaceSubrange(0..<8, with: $0) }
        withUnsafeBytes(of: second) { bytes.replaceSubrange(8..<16, with: $0) }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// 写成可以跨进程复用的映射文件(先写临时文件、同步到盘,再原子地换上)并映射回来。
    public static func writePersisted(
        _ columns: DiscoveryFeatureColumns, to url: URL, identity: String, key: Int64
    ) throws -> DiscoveryFeatureTable {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        let token = persistedToken(for: identity)
        do {
            try columns.write(to: temporary, revision: UInt64(bitPattern: key), token: token, persistedMarker: persistedMarker)
            // rename 原子地换上:正映射着旧文件的那份照样可读,别处不会看到写了一半的文件。
            guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        // 刚写的不再整份校验一遍(同一个进程刚算过校验和);来源、键、长度照样核对。
        guard let table = openPersisted(at: url, identity: identity, key: key, verifiesChecksum: false) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return table
    }

    /// 映射一个落盘的表:格式标记、来源、键、文件长度(与条数、各段长度算出的一致)、校验和都对得上才用,
    /// 否则 nil。校验和要整份读一遍(干净页,映射之后打分也要读到它们)。
    public static func openPersisted(
        at url: URL, identity: String, key: Int64, verifiesChecksum: Bool = true
    ) -> DiscoveryFeatureTable? {
        guard let storage = DiscoveryFeatureStorage(mapping: url) else { return nil }
        let header = storage.header
        guard header.persistedMarker == persistedMarker,
              header.token == persistedToken(for: identity),
              header.revision == UInt64(bitPattern: key),
              header.fileLength == UInt64(storage.length),
              let layout = DiscoveryFeatureLayout(validating: header, length: storage.length) else { return nil }
        if verifiesChecksum {
            let body = UnsafeRawBufferPointer(
                start: storage.base + DiscoveryFeatureHeader.size, count: storage.length - DiscoveryFeatureHeader.size
            )
            guard DiscoveryFileChecksum.of(body) == header.checksum else { return nil }
        }
        return DiscoveryFeatureTable(storage: storage, layout: layout, revision: UInt64(bitPattern: key))
    }
}
