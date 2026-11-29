import CryptoKit
import Foundation
import PrimuseKit

/// 自动上传的整理放在盘上的那一份(DL7):检查点、第一遍编好的歌、收到的封面。
///
/// 目录(`pending-library-upload/preparation/`)里:
/// - `songs.part`:第一遍编好的歌(逗号连起来,不带方括号),只往后接;检查点记下当时的长度,接着做时先截到那个长度;
/// - `cover-<n>.bin`:收到的封面(用户上传的、缓存的),存检查点时才写还没写过的那几张;
/// - `state-<n>.bin`:检查点的大块(歌单引用到的留下的歌、歌词名单、封面引用、艺人……),一条一条按长度写,不先拼成一棵
///   JSON 树(5.5 万首时几 MB,拼树要再翻几倍的内存);
/// - `checkpoint.json`:做到哪、各个文件多长、对应哪一份导出和哪一组整理条件 —— 最后写(整份原子替换),有它才算存下了。
/// 任何一样对不上(版本、导出、条件、长度、哈希)就整个丢掉、从导出重新整理:宁可多做,不接错。
final class PortableSnapshotPreparationStore: Sendable {
    let directory: URL
    /// 这份检查点属于哪一份导出(调用方给;整理再拼上自己的条件摘要)。
    let exportIdentity: String

    init(directory: URL, exportIdentity: String) {
        self.directory = directory
        self.exportIdentity = exportIdentity
    }

    var songBytesURL: URL { directory.appendingPathComponent("songs.part") }
    private var headerURL: URL { directory.appendingPathComponent("checkpoint.json") }

    /// 检查点的小头(JSON)。
    struct Header: Codable, Equatable {
        var formatVersion = 3
        /// 导出的身份 + 整理条件的摘要。
        var identity: String
        /// 1:过滤、编码歌;2:收专辑与歌的封面;3:只差收尾(艺人封面、拼出整份)。
        var pass: Int
        var position: TopLevelJSONArrayReader.Pages.Position
        var retainedCount: Int
        var songBytes: Int
        /// 导出里一共多少首(第一遍做完才知道)。
        var totalSongs: Int?
        var stateFile: String
        var stateBytes: Int
        var stateSHA256: String
        var covers: [CoverFile]
        /// 第一遍 / 第二遍开始时记下的歌词与封面缓存目录身份（传完登记时按实际读过的那一版算，晚到的新封面留给下一轮）。
        var capturedCacheIdentities: PortableSnapshotPreparationRun.CapturedCacheIdentities?
        /// 到这个检查点为止,整理一共做了多少毫秒(各次加起来)。
        var workMilliseconds: Int
        var savedAt: Date
    }

    struct CoverFile: Codable, Equatable {
        var id: String
        var file: String
        var bytes: Int
        /// 缓存的封面(id 就是内容的 SHA-256,读回时核对);false:用户上传或选的封面。
        var cached: Bool
    }

    /// 盘上这一份检查点(整份核对过);对不上为 nil(调用方丢掉、从头来)。
    func loadHeader(identity: String) -> (header: Header, state: Data)? {
        guard let data = try? Data(contentsOf: headerURL),
              let header = try? JSONDecoder().decode(Header.self, from: data),
              header.formatVersion == 3, header.identity == identity,
              let state = try? Data(contentsOf: directory.appendingPathComponent(header.stateFile), options: .alwaysMapped),
              state.count == header.stateBytes, Self.sha256Hex(state) == header.stateSHA256,
              let songSize = (try? songBytesURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? (header.songBytes == 0 ? 0 : nil),
              songSize >= header.songBytes else { return nil }
        return (header, state)
    }

    /// 读回检查点里的封面(映射着读,不进 malloc)。长度或哈希对不上为 nil。
    func loadCovers(_ files: [CoverFile]) -> (custom: [String: Data], cached: [String: Data])? {
        var custom: [String: Data] = [:]
        var cached: [String: Data] = [:]
        for file in files {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(file.file), options: .alwaysMapped),
                  data.count == file.bytes else { return nil }
            if file.cached {
                guard Self.sha256Hex(data) == file.id else { return nil }
                cached[file.id] = data
            } else {
                custom[file.id] = data
            }
        }
        return (custom, cached)
    }

    /// 写一张还没写过的封面,返回它的文件记录。
    func writeCover(id: String, data: Data, cached: Bool, index: Int) throws -> CoverFile {
        let name = "cover-\(index).bin"
        try data.write(to: directory.appendingPathComponent(name), options: .atomic)
        return CoverFile(id: id, file: name, bytes: data.count, cached: cached)
    }

    func makeStateWriter(sequence: Int) throws -> CheckpointRecordWriter {
        try CheckpointRecordWriter(url: directory.appendingPathComponent("state-\(sequence).bin"))
    }

    /// 存下检查点:小头最后写、整份原子替换;之后删掉旧的大块文件。
    func commit(_ header: Header) throws {
        try JSONEncoder().encode(header).write(to: headerURL, options: .atomic)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix("state-") && name != header.stateFile {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// 盘上有没有一份检查点(不核对;核对在接着做时)。
    var hasCheckpoint: Bool { FileManager.default.fileExists(atPath: headerURL.path) }

    /// 整个丢掉(小头先删:删到一半时剩下的文件没有小头,不会被当成检查点)。
    func discard() {
        try? FileManager.default.removeItem(at: headerURL)
        try? FileManager.default.removeItem(at: directory)
    }

    /// 准备一个空目录从头整理(之前的检查点、歌的字节、封面都删掉)。
    func reset() throws {
        discard()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// 盘上占了多少字节。
    var diskBytes: Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.reduce(0) { total, name in
            total + ((try? directory.appendingPathComponent(name).resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// 检查点大块的写法:一条一条按「8 字节长度 + 字节」写进文件,边写边算 SHA-256,不在内存里拼整份。
final class CheckpointRecordWriter {
    private let handle: FileHandle
    let url: URL
    private var buffer = Data()
    private var hasher = SHA256()
    private(set) var bytes = 0

    init(url: URL) throws {
        self.url = url
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        handle = try FileHandle(forWritingTo: url)
        buffer.reserveCapacity(1 << 20)
    }

    deinit { try? handle.close() }

    func int(_ value: Int) {
        withUnsafeBytes(of: Int64(value).littleEndian) { append(Data($0)) }
    }

    func bool(_ value: Bool) { int(value ? 1 : 0) }

    func string(_ value: String) {
        let utf8 = Data(value.utf8)
        int(utf8.count)
        append(utf8)
    }

    func strings<S: Collection>(_ values: S) where S.Element == String {
        int(values.count)
        for value in values { string(value) }
    }

    func dictionary(_ values: [String: String]) {
        int(values.count)
        for (key, value) in values {
            string(key)
            string(value)
        }
    }

    func data(_ value: Data) {
        int(value.count)
        append(value)
    }

    private func append(_ data: Data) {
        buffer.append(data)
        if buffer.count >= 1 << 20 { try? flush() }
    }

    private var failed: Error?

    private func flush() throws {
        guard !buffer.isEmpty else { return }
        hasher.update(data: buffer)
        bytes += buffer.count
        do {
            try handle.write(contentsOf: buffer)
        } catch {
            failed = error
        }
        buffer.removeAll(keepingCapacity: true)
    }

    /// 写完:关文件,交出长度与 SHA-256;中间写失败过就报错。
    func finish() throws -> (bytes: Int, sha256: String) {
        try flush()
        if let failed { throw failed }
        try handle.close()
        return (bytes, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

/// 读回 `CheckpointRecordWriter` 写的大块。越界、长度不对时报错(调用方丢掉检查点)。
struct CheckpointRecordReader {
    struct Malformed: Error {}

    private let bytes: Data
    private var offset: Int

    init(_ data: Data) {
        bytes = data
        offset = data.startIndex
    }

    var isAtEnd: Bool { offset == bytes.endIndex }

    mutating func int() throws -> Int {
        guard bytes.endIndex - offset >= 8 else { throw Malformed() }
        let start = offset - bytes.startIndex
        let value = bytes.withUnsafeBytes { raw in
            raw.loadUnaligned(fromByteOffset: start, as: Int64.self)
        }
        offset += 8
        return Int(Int64(littleEndian: value))
    }

    mutating func bool() throws -> Bool { try int() != 0 }

    mutating func data() throws -> Data {
        let count = try int()
        guard count >= 0, bytes.endIndex - offset >= count else { throw Malformed() }
        defer { offset += count }
        return bytes.subdata(in: offset..<(offset + count))
    }

    mutating func string() throws -> String {
        let count = try int()
        guard count >= 0, bytes.endIndex - offset >= count else { throw Malformed() }
        defer { offset += count }
        guard let value = String(data: bytes[offset..<(offset + count)], encoding: .utf8) else { throw Malformed() }
        return value
    }

    mutating func strings() throws -> [String] {
        let count = try int()
        guard count >= 0 else { throw Malformed() }
        var values: [String] = []
        values.reserveCapacity(min(count, 1 << 20))
        for _ in 0..<count { values.append(try string()) }
        return values
    }

    mutating func dictionary() throws -> [String: String] {
        let count = try int()
        guard count >= 0 else { throw Malformed() }
        var values: [String: String] = [:]
        values.reserveCapacity(min(count, 1 << 20))
        for _ in 0..<count {
            let key = try string()
            values[key] = try string()
        }
        return values
    }
}

/// 自动上传整理时第一遍编好的歌写进的那个文件(`songs.part`):只往后接,攒满 1 MiB 写一次;接着做时先截到检查点记下的长度。
/// 写不下去就报错(DL4 的临时文件会退回内存接着编;这里写不下去就不留这份,下次重新整理)。
final class ResumableSongBytesFile {
    private let handle: FileHandle
    private var buffer = Data()
    private(set) var count: Int
    private var failure: Error?

    /// `length`:接着做时检查点记下的长度(多出来的截掉);从头做时 0。
    init(url: URL, resumingAt length: Int) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        }
        handle = try FileHandle(forUpdating: url)
        try handle.truncate(atOffset: UInt64(length))
        _ = try handle.seekToEnd()
        count = length
        buffer.reserveCapacity(LibraryCatalogExportOutput.bufferLimit + LibraryCatalogExportOutput.bufferLimit / 4)
    }

    deinit { try? handle.close() }

    func append(_ byte: UInt8) { append(Data([byte])) }

    func append(_ bytes: Data) {
        count += bytes.count
        buffer.append(bytes)
        if buffer.count >= LibraryCatalogExportOutput.bufferLimit { flush() }
    }

    /// 缓冲里的写进文件(存检查点之前调;之后文件长度 = `count`)。
    func flush() {
        guard !buffer.isEmpty, failure == nil else { return }
        do {
            #if DEBUG
            if let limit = LibraryCatalogExportOutput.failsWritesBeyondBytesForTesting, count > limit {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            #endif
            try handle.write(contentsOf: buffer)
        } catch {
            failure = error
        }
        buffer.removeAll(keepingCapacity: true)
    }

    /// 写过的有没有出错(存检查点、交出之前看)。
    func check() throws {
        flush()
        if let failure { throw failure }
    }

    func close() throws {
        try check()
        try handle.close()
    }
}
