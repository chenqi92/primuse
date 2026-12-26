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

    static func reauthorizeOffMain(
        source: MusicSource,
        urls: [URL],
        allowVolumeRename: Bool = false
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            let scopedFlags = urls.map { $0.startAccessingSecurityScopedResource() }
            defer {
                for (url, started) in zip(urls, scopedFlags) where started {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            try reauthorize(source: source, urls: urls, allowVolumeRename: allowVolumeRename)
        }.value
    }

    /// Regrant access without changing a source's identity or the virtual paths
    /// already stored on its songs. Selecting a different disk must not redirect
    /// a pending delete onto similarly named files there.
    static func reauthorize(
        source: MusicSource,
        urls: [URL],
        allowVolumeRename: Bool = false
    ) throws {
        if let encoded = UserDefaults.standard.data(forKey: referencesKey(for: source.id)) {
            var stored = try JSONDecoder().decode([StoredReference].self, from: encoded)
            let originalPaths = stored.map { reference -> String in
                if let path = storedFileComparablePath(reference) {
                    return path
                }
                if stored.count == 1, let basePath = source.basePath, !basePath.isEmpty {
                    return comparablePath(forPath: basePath)
                }
                return ""
            }
            let selectedPaths = urls.map(comparablePath)
            guard let indices = reauthorizationIndices(
                originalPaths: originalPaths,
                selectedPaths: selectedPaths
            ) ?? volumeRenameReauthorizationIndices(
                originalPaths: originalPaths,
                selectedPaths: selectedPaths,
                allowTopLevelVolumeRoot: allowVolumeRename
            ) else { throw StoreError.originalSelectionRequired }
            for (url, index) in zip(urls, indices) {
                let original = stored[index]
                stored[index] = StoredReference(
                    virtualPathComponent: original.virtualPathComponent,
                    bookmarkData: try makeBookmark(for: url),
                    isDirectory: original.isDirectory,
                    folderBookmarkData: original.folderBookmarkData,
                    fileName: original.isDirectory ? original.fileName : url.lastPathComponent,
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
            let selectedPaths = urls.map(comparablePath)
            guard urls.count == 1,
                  reauthorizationIndices(originalPaths: [originalPath], selectedPaths: selectedPaths) != nil
                    || volumeRenameReauthorizationIndices(
                        originalPaths: [originalPath],
                        selectedPaths: selectedPaths,
                        allowTopLevelVolumeRoot: allowVolumeRename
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
    /// when the old volume mount no longer exists (or `allowTopLevelVolumeRoot` is explicitly set).
    static func volumeRenameReauthorizationIndices(
        originalPaths: [String],
        selectedPaths: [String],
        allowTopLevelVolumeRoot: Bool = false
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
            guard let selectedSplit = volumeSplit(selected),
                  (!selectedSplit.subpath.isEmpty || allowTopLevelVolumeRoot) else {
                return nil
            }
            let candidates = originalPaths.indices.filter { idx in
                guard !claimed.contains(idx),
                      let origSplit = volumeSplit(originalPaths[idx]) else { return false }
                let oldVolumeMissing = allowTopLevelVolumeRoot
                    || !FileManager.default.fileExists(atPath: origSplit.volumeRoot)
                guard oldVolumeMissing else { return false }
                if !selectedSplit.subpath.isEmpty {
                    return origSplit.subpath == selectedSplit.subpath
                }
                return origSplit.subpath.isEmpty
            }
            guard candidates.count == 1 else { return nil }
            claimed.insert(candidates[0])
            indices.append(candidates[0])
        }
        return indices
    }

    /// Updates or preserves multi-root / single-file `v1` bookmarks when editing a `.local`
    /// source in `AddSourceView` (`EXT-P1-4`). Returns the updated primary `basePath`.
    static func persistEditedSourceSelection(
        sourceID: String,
        pickedURLs: [URL],
        replacingRootIndex: Int? = nil
    ) throws -> String? {
        guard !pickedURLs.isEmpty else { return nil }
        let selection = try LocalFileSelection(pickedURLs)
        guard !selection.items.isEmpty else { return nil }
        let key = referencesKey(for: sourceID)
        if let encoded = UserDefaults.standard.data(forKey: key),
           var stored = try? JSONDecoder().decode([StoredReference].self, from: encoded),
           (stored.count > 1 || stored.contains(where: { !$0.isDirectory })) {
            if let replacingRootIndex, stored.indices.contains(replacingRootIndex), selection.items.count == 1 {
                let item = selection.items[0]
                let original = stored[replacingRootIndex]
                stored[replacingRootIndex] = StoredReference(
                    virtualPathComponent: original.virtualPathComponent,
                    bookmarkData: try makeBookmark(for: item.url),
                    isDirectory: item.isDirectory,
                    folderBookmarkData: item.isDirectory ? nil : original.folderBookmarkData,
                    fileName: item.isDirectory ? nil : item.url.lastPathComponent,
                    lastKnownPath: comparablePath(item.url)
                )
                mutationLock.withLock {
                    UserDefaults.standard.set(try? JSONEncoder().encode(stored), forKey: key)
                    UserDefaults.standard.removeObject(forKey: legacyKey(for: sourceID))
                }
                return stored.first?.lastKnownPath ?? item.url.path
            }
            if selection.items.count == 1 {
                // Append or update matching root without wiping sibling v1 roots!
                let item = selection.items[0]
                let targetPath = comparablePath(item.url)
                let existingPaths = stored.map { storedFileComparablePath($0) ?? "" }
                if let matchIdx = existingPaths.firstIndex(of: targetPath)
                    ?? volumeRenameReauthorizationIndices(
                        originalPaths: existingPaths,
                        selectedPaths: [targetPath],
                        allowTopLevelVolumeRoot: false
                    )?.first {
                    let original = stored[matchIdx]
                    stored[matchIdx] = StoredReference(
                        virtualPathComponent: original.virtualPathComponent,
                        bookmarkData: try makeBookmark(for: item.url),
                        isDirectory: item.isDirectory,
                        folderBookmarkData: original.folderBookmarkData,
                        fileName: item.isDirectory ? nil : item.url.lastPathComponent,
                        lastKnownPath: targetPath
                    )
                } else {
                    var used = Set(stored.compactMap { $0.virtualPathComponent?.lowercased() })
                    for idx in stored.indices where stored[idx].virtualPathComponent == nil {
                        let existingName = ((storedFileComparablePath(stored[idx]) ?? "Local Root") as NSString).lastPathComponent
                        let comp = existingName.isEmpty ? "Local Root" : existingName
                        used.insert(comp.lowercased())
                        stored[idx] = StoredReference(
                            virtualPathComponent: comp,
                            bookmarkData: stored[idx].bookmarkData,
                            isDirectory: stored[idx].isDirectory,
                            folderBookmarkData: stored[idx].folderBookmarkData,
                            fileName: stored[idx].fileName,
                            lastKnownPath: stored[idx].lastKnownPath
                        )
                    }
                    let raw = item.url.lastPathComponent.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespacesAndNewlines)
                    let base = raw.isEmpty ? "Local Item" : raw
                    var candidate = base
                    var suffix = 2
                    while !used.insert(candidate.lowercased()).inserted {
                        candidate = "\(base) (\(suffix))"
                        suffix += 1
                    }
                    stored.append(StoredReference(
                        virtualPathComponent: candidate,
                        bookmarkData: try makeBookmark(for: item.url),
                        isDirectory: item.isDirectory,
                        fileName: item.isDirectory ? nil : item.url.lastPathComponent,
                        lastKnownPath: targetPath
                    ))
                }
                let data = try JSONEncoder().encode(stored)
                mutationLock.withLock {
                    UserDefaults.standard.set(data, forKey: key)
                    UserDefaults.standard.removeObject(forKey: legacyKey(for: sourceID))
                }
                return stored.first.flatMap(storedFileComparablePath) ?? item.url.path
            }
            try saveReferences(sourceID: sourceID, selection: selection)
            return selection.items.first?.url.path
        }

        if let singleDir = selection.singleDirectory {
            try save(sourceID: sourceID, url: singleDir)
            return singleDir.path
        }
        try saveReferences(sourceID: sourceID, selection: selection)
        return selection.items.first?.url.path
    }

    /// Appends or refreshes external file bookmarks in a dedicated `.local` source (`EXT-P1-3`),
    /// returning the virtual source-relative `filePath` (`"/<virtualComponent>"`) for each URL.
    static func appendExternalFileReferences(
        sourceID: String,
        urls: [URL]
    ) throws -> [(url: URL, sourcePath: String)] {
        let key = referencesKey(for: sourceID)
        var stored: [StoredReference] = []
        if let encoded = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([StoredReference].self, from: encoded) {
            stored = decoded
        }
        var used = Set(stored.compactMap { $0.virtualPathComponent?.lowercased() })
        var results: [(url: URL, sourcePath: String)] = []
        for url in urls {
            let target = comparablePath(url)
            if let idx = stored.indices.first(where: { storedFileComparablePath(stored[$0]) == target }),
               let comp = stored[idx].virtualPathComponent {
                if let refreshed = try? makeBookmark(for: url) {
                    stored[idx] = StoredReference(
                        virtualPathComponent: comp,
                        bookmarkData: refreshed,
                        isDirectory: false,
                        folderBookmarkData: stored[idx].folderBookmarkData,
                        fileName: url.lastPathComponent,
                        lastKnownPath: target
                    )
                }
                results.append((url, "/\(comp)"))
                continue
            }
            let raw = url.lastPathComponent.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespacesAndNewlines)
            let base = raw.isEmpty ? "Track" : raw
            var comp = base
            var suffix = 2
            while !used.insert(comp.lowercased()).inserted {
                comp = "\(base) (\(suffix))"
                suffix += 1
            }
            stored.append(StoredReference(
                virtualPathComponent: comp,
                bookmarkData: try makeBookmark(for: url),
                isDirectory: false,
                fileName: url.lastPathComponent,
                lastKnownPath: target
            ))
            results.append((url, "/\(comp)"))
        }
        let encoded = try JSONEncoder().encode(stored)
        mutationLock.withLock {
            UserDefaults.standard.set(encoded, forKey: key)
            UserDefaults.standard.removeObject(forKey: legacyKey(for: sourceID))
        }
        return results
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
