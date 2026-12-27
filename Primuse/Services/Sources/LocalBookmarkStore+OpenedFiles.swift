#if os(iOS) || os(macOS)
import Foundation

extension LocalBookmarkStore {
    struct StoredReference: Codable {
        let virtualPathComponent: String?
        var bookmarkData: Data
        let isDirectory: Bool
        /// 单独添加的文件所在文件夹的授权,用户在保存歌词时另外给的。旧记录里没有。
        var folderBookmarkData: Data? = nil
        /// 授权文件夹时记下的文件名:文件自己的书签解不开时,从文件夹里按名字找回它。
        var fileName: String? = nil
        /// 最近一次保存或解开书签时它在哪里(见 `comparablePath`):书签解不开时靠它认出是哪一个。旧记录里没有。
        var lastKnownPath: String? = nil
        /// 从访达打开的文件当时在哪里;别的办法加进来的没有。
        var openedPath: String? = nil

        /// 同一项换了地方或者重新授权:在源里的名字不变(歌的路径跟着它),其余按新位置记。
        mutating func relocate(to url: URL, bookmark: Data) {
            let path = LocalBookmarkStore.comparablePath(url)
            bookmarkData = bookmark
            lastKnownPath = path
            if !isDirectory { fileName = url.lastPathComponent }
            if openedPath != nil { openedPath = path }
        }

        /// 从访达打开过、现在已经删掉:原来的文件夹还在,它不在了。外置盘没接上时文件夹也不在,不算。
        var isDeletedOpenedFile: Bool {
            guard let openedPath else { return false }
            return !FileManager.default.fileExists(atPath: openedPath)
                && FileManager.default.fileExists(atPath: (openedPath as NSString).deletingLastPathComponent)
        }
    }

    /// 把从访达打开的文件加进这个源,返回它们在源里的路径;已经加过的沿用原来的路径。
    /// 顺手清掉已经删掉的那些;记录读不懂时报错,不当成一份都没有。
    static func appendOpenedFiles(sourceID: String, urls: [URL]) throws -> [(url: URL, sourcePath: String)] {
        let key = referencesKey(for: sourceID)
        let opened = try urls.map { (url: $0, path: comparablePath($0), bookmark: try makeBookmark(for: $0)) }
        return try mutationLock.withLock {
            var stored: [StoredReference] = []
            if let encoded = UserDefaults.standard.data(forKey: key) {
                stored = try JSONDecoder().decode([StoredReference].self, from: encoded).compactMap(stillThere)
            }
            var used = Set(stored.compactMap { $0.virtualPathComponent?.lowercased() })
            let results = opened.map { file -> (url: URL, sourcePath: String) in
                if let index = stored.firstIndex(where: { $0.openedPath == file.path }),
                   let component = stored[index].virtualPathComponent {
                    stored[index].bookmarkData = file.bookmark
                    return (file.url, "/" + component)
                }
                let component = uniqueVirtualPathComponent(for: file.url, isDirectory: false, used: &used)
                stored.append(StoredReference(
                    virtualPathComponent: component, bookmarkData: file.bookmark, isDirectory: false,
                    fileName: file.url.lastPathComponent, lastKnownPath: file.path, openedPath: file.path
                ))
                return (file.url, "/" + component)
            }
            UserDefaults.standard.set(try JSONEncoder().encode(stored), forKey: key)
            UserDefaults.standard.removeObject(forKey: legacyKey(for: sourceID))
            return results
        }
    }

    /// 打开过的文件换了地方时记下新位置;已经删掉的返回 nil。
    private static func stillThere(_ reference: StoredReference) -> StoredReference? {
        guard let path = reference.openedPath, !FileManager.default.fileExists(atPath: path) else { return reference }
        guard let found = resolve(reference.bookmarkData)?.url else { return reference.isDeletedOpenedFile ? nil : reference }
        var moved = reference
        let nowAt = comparablePath(found)
        moved.openedPath = nowAt
        moved.lastKnownPath = nowAt
        return moved
    }

    /// 源里的名字不能重复。重名的文件把序号放在扩展名前面(「歌 (2).flac」),从路径上还看得出格式。
    static func uniqueVirtualPathComponent(for url: URL, isDirectory: Bool, used: inout Set<String>) -> String {
        let raw = url.lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = raw.isEmpty ? "Local Item" : raw
        let pathExtension = isDirectory ? "" : url.pathExtension
        let stem = pathExtension.isEmpty ? base : String(base.dropLast(pathExtension.count + 1))
        var candidate = base
        var suffix = 2
        while !used.insert(candidate.lowercased()).inserted {
            candidate = "\(stem) (\(suffix))" + (pathExtension.isEmpty ? "" : "." + pathExtension)
            suffix += 1
        }
        return candidate
    }
}
#endif
