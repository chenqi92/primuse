#if os(iOS) || os(macOS)
import Foundation
import PrimuseKit

extension LocalBookmarkStore {
    /// 比较两个本机路径用:解开符号链接(`/private/var` 与 `/var`),统一成组合形式的 Unicode。
    static func comparablePath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping
    }

    static func comparablePath(forPath path: String) -> String {
        comparablePath(URL(fileURLWithPath: path))
    }

    static func storedFileComparablePath(_ reference: StoredReference) -> String? {
        if let resolved = resolve(reference.bookmarkData)?.url {
            return comparablePath(resolved)
        }
        if let lastKnown = reference.lastKnownPath, !lastKnown.isEmpty {
            return comparablePath(forPath: lastKnown)
        }
        return nil
    }

    static func storedFileLastPathComponent(_ reference: StoredReference) -> String? {
        if let resolved = resolve(reference.bookmarkData)?.url {
            return resolved.lastPathComponent
        }
        if let fileName = reference.fileName, !fileName.isEmpty {
            return fileName
        }
        if let lastKnown = reference.lastKnownPath, !lastKnown.isEmpty {
            return (lastKnown as NSString).lastPathComponent
        }
        return nil
    }

    /// Non-blocking stored paths without invoking ScopedBookmarkAgent IPC.
    static func lastKnownReferencePaths(sourceID: String) -> [String] {
        guard let encoded = UserDefaults.standard.data(forKey: referencesKey(for: sourceID)),
              let stored = try? JSONDecoder().decode([StoredReference].self, from: encoded) else {
            return []
        }
        return stored.compactMap { ref in
            guard let path = ref.lastKnownPath, !path.isEmpty else { return nil }
            return path
        }
    }

    static func reauthorizeOffMain(source: MusicSource, urls: [URL]) async throws {
        try await Task.detached(priority: .userInitiated) {
            let scopedFlags = urls.map { $0.startAccessingSecurityScopedResource() }
            defer {
                for (url, started) in zip(urls, scopedFlags) where started {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            try reauthorize(source: source, urls: urls)
        }.value
    }

    /// Regrant access without changing a source's identity or the virtual paths
    /// already stored on its songs. Selecting a different disk must not redirect
    /// a pending delete onto similarly named files there, so only the exact
    /// original locations are accepted.
    static func reauthorize(source: MusicSource, urls: [URL]) throws {
        let selected = try urls.map { (url: $0, path: comparablePath($0), bookmark: try makeBookmark(for: $0)) }
        let key = referencesKey(for: source.id)
        let updatedReferences = try mutationLock.withLock { () -> Bool in
            guard let encoded = UserDefaults.standard.data(forKey: key) else { return false }
            var stored = try JSONDecoder().decode([StoredReference].self, from: encoded)
            let originalPaths = stored.map { reference -> String in
                if let path = storedFileComparablePath(reference) { return path }
                guard stored.count == 1, let basePath = source.basePath, !basePath.isEmpty else { return "" }
                return comparablePath(forPath: basePath)
            }
            guard let indices = reauthorizationIndices(
                originalPaths: originalPaths, selectedPaths: selected.map(\.path)
            ) else { throw StoreError.originalSelectionRequired }
            for (item, index) in zip(selected, indices) {
                stored[index].relocate(to: item.url, bookmark: item.bookmark)
            }
            UserDefaults.standard.set(try JSONEncoder().encode(stored), forKey: key)
            return true
        }
        guard !updatedReferences else { return }
        let originalPath = UserDefaults.standard.data(forKey: legacyKey(for: source.id))
            .flatMap { resolve($0)?.url }.map(comparablePath)
            ?? source.basePath.flatMap { $0.isEmpty ? nil : comparablePath(forPath: $0) } ?? ""
        guard urls.count == 1,
              reauthorizationIndices(originalPaths: [originalPath], selectedPaths: selected.map(\.path)) != nil
        else { throw StoreError.originalSelectionRequired }
        try save(sourceID: source.id, url: urls[0])
    }

    static func reauthorizationIndices(originalPaths: [String], selectedPaths: [String]) -> [Int]? {
        // 认不出原来位置的(旧记录、书签又解不开)记成空字符串,可能不止一个,不参与比较。
        let known = originalPaths.filter { !$0.isEmpty }
        guard !selectedPaths.isEmpty,
              Set(selectedPaths).count == selectedPaths.count,
              Set(known).count == known.count else { return nil }
        var indices: [Int] = []
        for path in selectedPaths {
            guard !path.isEmpty, let index = originalPaths.firstIndex(of: path) else { return nil }
            indices.append(index)
        }
        return indices
    }

    private static func volumeSplit(_ path: String) -> (volumeRoot: String, subpath: String)? {
        let prefixes = ["/Volumes/", "/private/var/Volumes/"]
        guard let prefix = prefixes.first(where: { path.hasPrefix($0) }) else { return nil }
        let rest = String(path.dropFirst(prefix.count))
        guard !rest.isEmpty else { return nil }
        let parts = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        guard let volName = parts.first else { return nil }
        let volumeRoot = prefix + String(volName)
        let subpath = parts.count > 1 ? String(parts[1]) : ""
        return (volumeRoot, subpath)
    }

    /// Matches `/Volumes/<OldName>/<RelativeSubpath>` against `/Volumes/<NewName>/<RelativeSubpath>`
    /// when the old volume mount no longer exists. Only for the edit page, where
    /// the person says where the folder is now; never to confirm a deletion.
    static func volumeRenameReauthorizationIndices(
        originalPaths: [String],
        selectedPaths: [String]
    ) -> [Int]? {
        guard !selectedPaths.isEmpty,
              Set(selectedPaths).count == selectedPaths.count else { return nil }
        var claimed = Set<Int>()
        var indices: [Int] = []
        for selected in selectedPaths {
            if let exact = originalPaths.firstIndex(of: selected), !claimed.contains(exact) {
                claimed.insert(exact)
                indices.append(exact)
                continue
            }
            guard let selectedSplit = volumeSplit(selected), !selectedSplit.subpath.isEmpty else { return nil }
            let candidates = originalPaths.indices.filter { idx in
                guard !claimed.contains(idx),
                      let origSplit = volumeSplit(originalPaths[idx]) else { return false }
                return origSplit.subpath == selectedSplit.subpath
                    && !FileManager.default.fileExists(atPath: origSplit.volumeRoot)
            }
            guard candidates.count == 1 else { return nil }
            claimed.insert(candidates[0])
            indices.append(candidates[0])
        }
        return indices
    }

    /// 编辑本地音乐源时换了或加了文件夹。由几个文件夹、文件并成的源只动选中的那一项(`replacingRootIndex`),
    /// 没指明是哪一项就加进去,其余的授权不变;原来只有一个文件夹的,换成新选的。返回源的 `basePath`。
    static func persistEditedSourceSelection(
        sourceID: String,
        pickedURLs: [URL],
        replacingRootIndex: Int? = nil
    ) throws -> String? {
        guard !pickedURLs.isEmpty else { return nil }
        let selection = try LocalFileSelection(pickedURLs)
        guard let first = selection.items.first else { return nil }
        if selection.items.count == 1,
           let path = try updateStoredRoots(sourceID: sourceID, with: first, replacing: replacingRootIndex) {
            return path
        }
        if let folder = selection.singleDirectory {
            try save(sourceID: sourceID, url: folder)
        } else {
            try saveReferences(sourceID: sourceID, selection: selection)
        }
        return first.url.path
    }

    /// 源不是由几项并成的返回 nil。同一个文件夹(或者改了名的磁盘上的同一个文件夹)再选一次,只更新它的授权。
    private static func updateStoredRoots(
        sourceID: String, with item: LocalFileSelection.Item, replacing rootIndex: Int?
    ) throws -> String? {
        let key = referencesKey(for: sourceID)
        let bookmark = try makeBookmark(for: item.url)
        let targetPath = comparablePath(item.url)
        return try mutationLock.withLock { () -> String? in
            guard let encoded = UserDefaults.standard.data(forKey: key),
                  var stored = try? JSONDecoder().decode([StoredReference].self, from: encoded),
                  stored.count > 1 || stored.contains(where: { !$0.isDirectory }) else { return nil }
            let paths = stored.map { storedFileComparablePath($0) ?? "" }
            let index = rootIndex ?? paths.firstIndex(of: targetPath)
                ?? volumeRenameReauthorizationIndices(originalPaths: paths, selectedPaths: [targetPath])?.first
            if let index {
                // 文件只能换成文件,文件夹只能换成文件夹:歌在源里的路径是按这个记的。
                guard stored.indices.contains(index), stored[index].isDirectory == item.isDirectory else {
                    throw StoreError.originalSelectionRequired
                }
                stored[index].relocate(to: item.url, bookmark: bookmark)
            } else {
                var used = Set(stored.compactMap { $0.virtualPathComponent?.lowercased() })
                stored.append(StoredReference(
                    virtualPathComponent: uniqueVirtualPathComponent(for: item.url, isDirectory: item.isDirectory, used: &used),
                    bookmarkData: bookmark,
                    isDirectory: item.isDirectory,
                    fileName: item.isDirectory ? nil : item.url.lastPathComponent,
                    lastKnownPath: targetPath
                ))
            }
            UserDefaults.standard.set(try JSONEncoder().encode(stored), forKey: key)
            return storedFileComparablePath(stored[0]) ?? item.url.path
        }
    }

    static func makeBookmark(for url: URL) throws -> Data {
        try withBookmarkAccess(url) {
            try url.bookmarkData(
                options: bookmarkCreationOptions,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }
    }

    /// On macOS, URLs freshly returned by `NSOpenPanel` already carry sandbox
    /// permission and `startAccessingSecurityScopedResource()` commonly returns
    /// `false`; only pair `stopAccessing` when it returned `true`. On iOS,
    /// picker URLs require an explicit security-scoped access grant.
    static func withBookmarkAccess<T>(
        _ url: URL,
        operation: () throws -> T
    ) throws -> T {
        #if os(macOS)
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try operation()
        #else
        return try withSecurityScope(url, operation: operation)
        #endif
    }

    static func withSecurityScope<T>(
        _ url: URL,
        operation: () throws -> T
    ) throws -> T {
        let accessed = url.startAccessingSecurityScopedResource()
        guard accessed else { throw StoreError.permissionDenied }
        defer { url.stopAccessingSecurityScopedResource() }
        return try operation()
    }

    /// 单独添加的文件自己的书签解不开(比如被别的工具整个换掉了),但授权过它所在的文件夹:
    /// 按记下的文件名在文件夹里找回它,当成要刷新的书签处理。找不到才算这条引用丢了。
    /// 在父文件夹安全作用域仍然生效期间查找并刷新子文件书签,避免 `defer` 退出作用域后刷新失败。
    static func recoveredFileReference(
        _ reference: StoredReference,
        folder: URL?,
        refreshBookmark: Bool = true
    ) -> (url: URL, isStale: Bool, refreshedBookmark: Data?)? {
        guard !reference.isDirectory, let folder, let fileName = reference.fileName, !fileName.isEmpty else {
            return nil
        }
        let candidate = folder.appendingPathComponent(fileName)
        let accessed = folder.startAccessingSecurityScopedResource()
        defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
        guard FileManager.default.fileExists(atPath: candidate.path) else { return nil }
        let refreshedBookmark: Data?
        if refreshBookmark {
            let childAccessed = candidate.startAccessingSecurityScopedResource()
            defer { if childAccessed { candidate.stopAccessingSecurityScopedResource() } }
            refreshedBookmark = try? candidate.bookmarkData(
                options: bookmarkCreationOptions,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } else {
            refreshedBookmark = nil
        }
        plog("📁 Local reference recovered through its granted folder name=\(fileName) refreshed=\(refreshedBookmark != nil)")
        return (candidate, true, refreshedBookmark)
    }

    /// 解开一条引用。文件自己的书签解不开、但授权过所在文件夹的,按记下的名字在文件夹里找回它。
    static func resolvedEntry(
        _ reference: StoredReference,
        folder: URL?,
        refreshBookmark: Bool
    ) -> (url: URL, isStale: Bool, refreshedBookmark: Data?)? {
        if let direct = resolve(reference.bookmarkData) { return (direct.url, direct.isStale, nil) }
        return recoveredFileReference(reference, folder: folder, refreshBookmark: refreshBookmark)
    }

    static func resolve(_ data: Data) -> (url: URL, isStale: Bool)? {
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: bookmarkResolutionOptions,
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else { return nil }
        return (url, stale)
    }
}
#endif
