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

    /// Regrant access without changing a source's identity or the virtual paths
    /// already stored on its songs. Selecting a different disk must not redirect
    /// a pending delete onto similarly named files there.
    static func reauthorize(source: MusicSource, urls: [URL]) throws {
        if let encoded = UserDefaults.standard.data(forKey: referencesKey(for: source.id)) {
            var stored = try JSONDecoder().decode([StoredReference].self, from: encoded)
            let originalPaths = stored.map { reference -> String in
                if let resolved = resolve(reference.bookmarkData)?.url {
                    return comparablePath(resolved)
                }
                if let lastKnown = reference.lastKnownPath, !lastKnown.isEmpty {
                    return comparablePath(forPath: lastKnown)
                }
                if stored.count == 1, let basePath = source.basePath, !basePath.isEmpty {
                    return comparablePath(forPath: basePath)
                }
                return ""
            }
            guard let indices = reauthorizationIndices(
                originalPaths: originalPaths,
                selectedPaths: urls.map(comparablePath)
            ) else { throw StoreError.originalSelectionRequired }
            for (url, index) in zip(urls, indices) {
                let original = stored[index]
                stored[index] = StoredReference(
                    virtualPathComponent: original.virtualPathComponent,
                    bookmarkData: try makeBookmark(for: url),
                    isDirectory: original.isDirectory,
                    folderBookmarkData: original.folderBookmarkData,
                    fileName: original.fileName,
                    lastKnownPath: comparablePath(url)
                )
            }
            store(try JSONEncoder().encode(stored), forKey: referencesKey(for: source.id))
        } else {
            let originalPath: String = {
                if let data = UserDefaults.standard.data(forKey: legacyKey(for: source.id)),
                   let resolved = resolve(data)?.url {
                    return comparablePath(resolved)
                }
                if let basePath = source.basePath, !basePath.isEmpty {
                    return comparablePath(forPath: basePath)
                }
                return ""
            }()
            guard urls.count == 1,
                  reauthorizationIndices(
                    originalPaths: [originalPath],
                    selectedPaths: urls.map(comparablePath)
                  ) != nil
            else { throw StoreError.originalSelectionRequired }
            try save(sourceID: source.id, url: urls[0])
        }
    }

    static func reauthorizationIndices(originalPaths: [String], selectedPaths: [String]) -> [Int]? {
        guard !selectedPaths.isEmpty,
              Set(selectedPaths).count == selectedPaths.count,
              Set(originalPaths).count == originalPaths.count else { return nil }
        var indices: [Int] = []
        for path in selectedPaths {
            guard !path.isEmpty, let index = originalPaths.firstIndex(of: path) else { return nil }
            indices.append(index)
        }
        return indices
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
