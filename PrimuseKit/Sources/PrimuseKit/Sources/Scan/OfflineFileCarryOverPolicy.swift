import Foundation

/// 换了扫描目录后，同一个文件会按新路径重新入库，旧路径上的歌被移除，已经下载到本机的那份字节并没有变。
/// 这里把两边按文件名、大小和版本一一对上，好让离线文件跟着搬到新路径名下。对不准的不认，宁可重下。
public enum OfflineFileCarryOverPolicy {
    public struct File: Sendable, Equatable {
        public let path: String
        public let size: Int64
        public let modified: Date?
        public let revision: String?

        public init(path: String, size: Int64, modified: Date?, revision: String?) {
            self.path = path
            self.size = size
            self.modified = modified
            self.revision = revision
        }

        public init(_ song: Song) {
            self.init(path: song.filePath, size: song.fileSize, modified: song.lastModified, revision: song.revision)
        }
    }

    /// 同名同大小的文件多到这个数，就分不清谁是谁，也不值得两两比较。
    static let largestGroup = 64

    /// 被移除的路径 → 现在的路径。两边都只能对上唯一的一个；有几份时取目录名相同得最多的那份，仍并列就不认。
    public static func destinations(removed: [File], present: [File]) -> [String: String] {
        let gone = grouped(removed), here = grouped(present)
        var result: [String: String] = [:]
        for (key, sources) in gone {
            guard let targets = here[key], sources.count <= largestGroup, targets.count <= largestGroup else { continue }
            let forward = sources.map { best(for: $0, among: targets) }
            let backward = targets.map { best(for: $0, among: sources) }
            for (index, source) in sources.enumerated() {
                guard let target = forward[index], backward[target] == index else { continue }
                result[source.path] = targets[target].path
            }
        }
        return result
    }

    /// 名字和大小已经相同，再看版本。服务器给了版本号或修改时间就以它为准；都没给时，还要求上一级目录同名。
    public static func isSameFile(_ old: File, _ new: File) -> Bool {
        guard old.size > 0, old.size == new.size, name(old.path) == name(new.path) else { return false }
        if let before = version(old.revision), let after = version(new.revision) { return before == after }
        if old.modified != nil, new.modified != nil {
            return !ServerSongCatalogMergePolicy.modificationTimeChanged(existing: old.modified, incoming: new.modified)
        }
        return sharedTrailingComponents(old.path, new.path) >= 2
    }

    private struct Key: Hashable {
        let name: Substring
        let size: Int64
    }

    /// CUE 分轨共用一个文件，同一路径只算一次。
    private static func grouped(_ files: [File]) -> [Key: [File]] {
        var seen = Set<String>(), groups: [Key: [File]] = [:]
        for file in files where file.size > 0 && seen.insert(file.path).inserted {
            groups[Key(name: name(file.path), size: file.size), default: []].append(file)
        }
        return groups
    }

    private static func best(for file: File, among candidates: [File]) -> Int? {
        var winner: Int?, score = 0, tied = false
        for (index, candidate) in candidates.enumerated() where isSameFile(file, candidate) {
            let shared = sharedTrailingComponents(file.path, candidate.path)
            if shared > score {
                (winner, score, tied) = (index, shared, false)
            } else if shared == score {
                tied = true
            }
        }
        return tied ? nil : winner
    }

    private static func name(_ path: String) -> Substring {
        path.split(separator: "/").last ?? ""
    }

    private static func version(_ revision: String?) -> String? {
        guard let value = revision?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value.lowercased()
    }

    private static func sharedTrailingComponents(_ one: String, _ other: String) -> Int {
        var count = 0
        for (left, right) in zip(one.split(separator: "/").reversed(), other.split(separator: "/").reversed()) {
            guard left == right else { break }
            count += 1
        }
        return count
    }
}
