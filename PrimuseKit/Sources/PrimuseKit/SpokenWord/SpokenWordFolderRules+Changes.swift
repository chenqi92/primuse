import Foundation

// MARK: - 标签换了哪几处

extension SpokenWordFolderRules {
    /// 一个源的标签记下来的样子。曲库目录存着「此刻的类别是按哪些标签判的」,下次打开时手上只有新标签,靠它比出改了哪几个文件夹。
    struct SourceTags: Codable, Equatable, Sendable {
        /// 按路径寻址的源:文件夹(`LibraryFolderScanRoot.identityPath`)→ 类别。
        var folders: [String: ListeningContentKind] = [:]
        /// 这些文件夹的路径按原样比(不按百分号解码)。
        var usesNativePaths = false
        /// 整个源、服务端各个库的标签。变了要把整个源的歌都重判一遍。
        var wide = ""
        /// 按文件编号寻址的网盘:标签目录里各个文件的摘要。只看得出变没变,变的是哪些要拿两份规则比(`changedFiles`)。
        var files = ""

        static let untagged = SourceTags()
    }

    /// 有标签的源各自的样子。一样的标签得到一样的结果,与先后、启动无关。
    var sourceTags: [String: SourceTags] {
        var result: [String: SourceTags] = [:]
        for (sourceID, kinds) in rootKinds {
            result[sourceID, default: .untagged].folders = kinds
            result[sourceID, default: .untagged].usesNativePaths = policies[sourceID]?.encoding == .native
        }
        for sourceID in Set(wholeSources.keys).union(audiobookshelfSourceIDs).union(libraryKinds.keys) {
            result[sourceID, default: .untagged].wide = wideTags(of: sourceID)
        }
        for (sourceID, kinds) in taggedFileKinds {
            result[sourceID, default: .untagged].files = Self.digest(of: kinds)
        }
        return result
    }

    private func wideTags(of sourceID: String) -> String {
        var parts: [String] = []
        if let whole = wholeSources[sourceID] { parts.append("source=\(whole.rawValue)") }
        if audiobookshelfSourceIDs.contains(sourceID) { parts.append("audiobookshelf") }
        let libraries = libraryKinds[sourceID] ?? [:]
        for libraryID in libraries.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            guard let tag = libraries[libraryID] else { continue }
            parts.append("library:\(libraryID)=\(tag.kind.rawValue)\(tag.explicitBook ? "!" : "")")
        }
        return parts.joined(separator: "\u{1}")
    }

    /// 与先后无关的摘要:逐项 FNV-1a,再相加。一个标签目录里可以有几十万个文件,不为它排一遍序。
    private static func digest(of kinds: [String: ListeningContentKind]) -> String {
        var total: UInt64 = 0
        for (file, kind) in kinds {
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            func mix(_ byte: UInt8) {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
            for byte in file.utf8 { mix(byte) }
            mix(1)
            for byte in kind.rawValue.utf8 { mix(byte) }
            total = total &+ hash
        }
        return String(total, radix: 16) + "-" + String(kinds.count)
    }

    /// 按文件编号寻址的网盘:这两份规则之间类别不同的文件(换了类别的、有了标签的、没了标签的)。
    static func changedFiles(sourceID: String, from old: SpokenWordFolderRules, to new: SpokenWordFolderRules) -> [String] {
        let before = old.taggedFileKinds[sourceID] ?? [:], after = new.taggedFileKinds[sourceID] ?? [:]
        var changed: [String] = []
        for (file, kind) in after where before[file] != kind { changed.append(file) }
        for file in before.keys where after[file] == nil { changed.append(file) }
        return changed
    }
}
