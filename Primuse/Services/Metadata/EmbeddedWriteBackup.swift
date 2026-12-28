import Foundation
import PrimuseKit

/// 写入用户音频文件之前先留一份备份，写入或核对失败时把原来的字节放回去。
/// 备份用文件复制（APFS 上是写时复制，不整份读进内存），放在文件旁边，放不下
/// （目录只读、沙盒外的挂载盘等）再退到系统临时目录。放回时先试原子替换，
/// 替换不了（安全范围目录、远程挂载盘不让在目录里建文件）就把备份按块写回原文件。
enum EmbeddedWriteBackup {
    /// 执行 `operation`；抛错（含取消）时文件恢复成执行前的字节再把错误抛出去。
    static func protecting<T>(_ url: URL, operation: () async throws -> T) async throws -> T {
        let backup = try makeBackup(of: url)
        do {
            let result = try await operation()
            try? FileManager.default.removeItem(at: backup)
            return result
        } catch {
            restore(url, from: backup)
            throw error
        }
    }

    private static func makeBackup(of url: URL) throws -> URL {
        let name = ".primuse-tag-backup-\(UUID().uuidString)"
        let ext = url.pathExtension
        let candidates = [
            url.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(ext),
            FileManager.default.temporaryDirectory.appendingPathComponent(name).appendingPathExtension(ext)
        ]
        var failure: Error?
        for candidate in candidates {
            do {
                try FileManager.default.copyItem(at: url, to: candidate)
                return candidate
            } catch {
                failure = error
                try? FileManager.default.removeItem(at: candidate)
            }
        }
        throw failure ?? CocoaError(.fileWriteUnknown)
    }

    /// 恢复失败时备份留在原处，不删：那是原文件仅存的一份。
    @discardableResult
    static func restore(_ url: URL, from backup: URL) -> Bool {
        if (try? hasSameBytes(url, backup)) == true {
            try? FileManager.default.removeItem(at: backup)
            return true
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: backup)
            return true
        } catch {
            plog("⚠️ Atomic restore of \(url.lastPathComponent) failed (\(error.localizedDescription)); copying the backup back")
        }
        do {
            try copyBytes(from: backup, into: url)
            try? FileManager.default.removeItem(at: backup)
            return true
        } catch {
            plog("⚠️ Could not restore \(url.lastPathComponent); the original is kept at \(backup.path): \(error.localizedDescription)")
            return false
        }
    }

    private static func copyBytes(from source: URL, into destination: URL) throws {
        if !FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.copyItem(at: source, to: destination)
            return
        }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        try output.truncate(atOffset: 0)
        try input.forEachChunk { try output.write(contentsOf: $0) }
        try output.synchronize()
    }

    private static func hasSameBytes(_ lhs: URL, _ rhs: URL) throws -> Bool {
        let a = try FileHandle(forReadingFrom: lhs)
        defer { try? a.close() }
        let b = try FileHandle(forReadingFrom: rhs)
        defer { try? b.close() }
        var same = true
        while same, try autoreleasepool(invoking: {
            let left = try a.read(upToCount: 1 << 20) ?? Data()
            same = try left == b.read(upToCount: 1 << 20) ?? Data()
            return !left.isEmpty
        }) {}
        return same
    }
}
