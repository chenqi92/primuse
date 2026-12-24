import Foundation

/// A rollback journal keeps a multi-file snapshot recoverable if a write fails
/// or the process exits between individual atomic replacements.
public struct SnapshotFileTransaction {
    private struct Entry: Codable {
        let destination: URL
        let backupName: String?
    }
    private struct Journal: Codable { let entries: [Entry] }
    /// 同一份字节要写到两个地方时,这么大以上才值得克隆。
    static let cloneThreshold = 1 << 20
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public func recover() throws {
        let fm = FileManager.default
        let journalURL = directory.appendingPathComponent("journal.json")
        guard fm.fileExists(atPath: journalURL.path) else { return }
        let journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL))
        if !fm.fileExists(atPath: directory.appendingPathComponent("committed").path) {
            for entry in journal.entries {
                if let backup = entry.backupName {
                    try Data(contentsOf: directory.appendingPathComponent(backup))
                        .write(to: entry.destination, options: .atomic)
                } else if fm.fileExists(atPath: entry.destination.path) {
                    try fm.removeItem(at: entry.destination)
                }
            }
        }
        try fm.removeItem(at: directory)
    }

    public func apply(_ files: [URL: Data], writer: (Data, URL) throws -> Void = {
        try $0.write(to: $1, options: .atomic)
    }) throws {
        try recover()
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.path) { try fm.removeItem(at: directory) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var entries: [Entry] = []
        let ordered = files.keys.sorted { $0.path < $1.path }
        for (index, destination) in ordered.enumerated() {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let backup = fm.fileExists(atPath: destination.path) ? "backup-\(index)" : nil
            if let backup {
                try fm.copyItem(at: destination, to: directory.appendingPathComponent(backup))
            }
            entries.append(Entry(destination: destination, backupName: backup))
        }
        try JSONEncoder().encode(Journal(entries: entries))
            .write(to: directory.appendingPathComponent("journal.json"), options: .atomic)
        do {
            var written: [(data: Data, url: URL)] = []
            for destination in ordered {
                let data = files[destination]!
                // 整库快照与它的待导入副本是同一份几十 MB 的字节:第二份克隆第一份,不再写一遍盘。
                if let twin = written.first(where: { Self.sharesBytes($0.data, data) }),
                   clone(twin.url, to: destination) { continue }
                try writer(data, destination)
                if data.count >= Self.cloneThreshold { written.append((data, destination)) }
            }
            try Data().write(to: directory.appendingPathComponent("committed"), options: .atomic)
        } catch {
            try recover()
            throw error
        }
        // A committed journal can be cleaned at the next launch as well; a
        // cleanup error must not turn a successfully installed snapshot into a retry.
        try? recover()
    }

    /// 只认同一块内存,不逐字节比。
    private static func sharesBytes(_ first: Data, _ second: Data) -> Bool {
        guard first.count >= cloneThreshold, first.count == second.count else { return false }
        return first.withUnsafeBytes { a in second.withUnsafeBytes { b in a.baseAddress == b.baseAddress } }
    }

    /// 先在事务目录里克隆好,再改名换上去,中途退出不会留下半份文件。做不到时返回 false,由调用方照常写。
    private func clone(_ source: URL, to destination: URL) -> Bool {
        let staged = directory.appendingPathComponent("clone-\(UUID().uuidString)")
        guard (try? FileManager.default.copyItem(at: source, to: staged)) != nil else { return false }
        if rename(staged.path, destination.path) == 0 { return true }
        try? FileManager.default.removeItem(at: staged)
        return false
    }
}
