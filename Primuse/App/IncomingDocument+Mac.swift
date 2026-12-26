#if os(macOS)
import AppKit
import Foundation
import PrimuseKit

@MainActor
extension PrimuseAppDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        let fileURLs = urls.filter(\.isFileURL)
        let schemeURLs = urls.filter { !$0.isFileURL }
        if !fileURLs.isEmpty {
            openMainWindow()
            Task { @MainActor in
                await IncomingDocument.openMacBatch(fileURLs, listeningShare: ListeningShareCoordinator.shared)
            }
        }
        for url in schemeURLs {
            _ = ListeningSpaceOpenRequest.shared.handle(url)
                || PinnedWidgetLinkHandler.handle(url)
                || MacOAuthBridge.shared.handle(url)
        }
    }
}

extension IncomingDocument {
    static let macExternalOpenSourceIDKey = "primuse.macExternalOpenSourceID.v1"
    private static let macToastKey = "macIncomingAudio"
    private static let localBookmarksV1KeyPrefix = "primuse.localBookmarks.v1."
    private static let localBookmarkLegacyKeyPrefix = "primuse.localBookmark."
    private static let externalBookmarkLock = NSLock()
    @MainActor private static var recentMacOpenStamps: [String: ContinuousClock.Instant] = [:]

    /// Matches `LocalBookmarkStore`'s `v1` bookmark payload schema so external
    /// file references written here are resolved seamlessly by `LocalBookmarkStore`
    /// and `LocalFileSource` while preserving any sidecar folder grants.
    private struct ExternalStoredReference: Codable {
        let virtualPathComponent: String?
        let bookmarkData: Data
        let isDirectory: Bool
        var folderBookmarkData: Data? = nil
        var fileName: String? = nil
        var lastKnownPath: String? = nil
    }

    private struct ResolvedSourceRoot {
        let source: MusicSource
        let rootPath: String
        let virtualComponent: String?
        let isDirectory: Bool
    }

    struct MacOpenEnvironment {
        let sourcesStore: SourcesStore
        let musicLibrary: MusicLibrary
        let playSong: @MainActor (Song) async -> Void
        let playSongFromURL: @MainActor (Song, URL) async -> Void
        let refreshConnector: @MainActor (String) async -> Void
        let scanSource: @MainActor (MusicSource) -> Void
        let showToast: @MainActor (PMToastItem) -> Void
        let bringMainWindowToFront: @MainActor () -> Void
        let externalSourceIDDefaultsKey: String

        @MainActor
        static var live: MacOpenEnvironment {
            let services = AppServices.shared
            return MacOpenEnvironment(
                sourcesStore: services.sourcesStore,
                musicLibrary: services.musicLibrary,
                playSong: { song in
                    await services.playerService.play(song: song)
                },
                playSongFromURL: { song, url in
                    await services.playerService.play(song: song, from: url)
                },
                refreshConnector: { sourceID in
                    await services.sourceManager.refreshConnector(for: sourceID, force: true)
                },
                scanSource: { source in
                    services.scanService.scanSource(
                        source,
                        sourceManager: services.sourceManager,
                        library: services.musicLibrary,
                        sourceStore: services.sourcesStore,
                        scraperService: services.scraperService
                    )
                },
                showToast: { item in
                    PMToastPresenter.shared.show(item)
                },
                bringMainWindowToFront: {
                    PrimuseAppDelegate.shared?.openMainWindow()
                },
                externalSourceIDDefaultsKey: IncomingDocument.macExternalOpenSourceIDKey
            )
        }
    }

    struct ExistingLocalSourceMatch: Sendable, Equatable {
        let source: MusicSource
        let relativePath: String
        let physicalURL: URL
        let fileSize: Int64
    }

    struct ClassifiedMacIncomingBatch: Sendable {
        var inSourceMatches: [ExistingLocalSourceMatch] = []
        var newFolders: [URL] = []
        var externalFiles: [(url: URL, fileSize: Int64)] = []
    }

    enum FolderOverlapKind: Sendable, Equatable {
        case exactDuplicate
        case coveredByExisting
        case coversExisting
    }

    struct FolderOverlapMatch: Sendable, Equatable {
        let existingSource: MusicSource
        let kind: FolderOverlapKind
        let candidatePath: String
        let existingPath: String
    }

    @MainActor
    static func resetMacOpenDeduplicationForTesting() {
        recentMacOpenStamps.removeAll()
    }

    @MainActor
    static func openMacBatch(
        _ urls: [URL],
        listeningShare: ListeningShareCoordinator,
        startPlayback: Bool = true
    ) async {
        await openMacBatch(
            urls,
            listeningShare: listeningShare,
            startPlayback: startPlayback,
            environment: .live
        )
    }

    @MainActor
    static func openMacBatch(
        _ urls: [URL],
        listeningShare: ListeningShareCoordinator,
        startPlayback: Bool = true,
        environment: MacOpenEnvironment
    ) async {
        let now = ContinuousClock.now
        recentMacOpenStamps = recentMacOpenStamps.filter { now - $0.value < .seconds(0.8) }
        var shareURLs: [URL] = []
        var mediaURLs: [URL] = []
        for url in urls where url.isFileURL {
            if url.pathExtension.lowercased() == ListeningSharePackage.fileExtension {
                shareURLs.append(url)
                continue
            }
            let normalizedPath = url.standardizedFileURL.path.precomposedStringWithCanonicalMapping
            let key = "\(startPlayback):\(normalizedPath)"
            guard recentMacOpenStamps[key] == nil else { continue }
            recentMacOpenStamps[key] = now
            mediaURLs.append(url)
        }
        for shareURL in shareURLs {
            await listeningShare.open(shareURL)
        }
        if !mediaURLs.isEmpty {
            if startPlayback {
                environment.bringMainWindowToFront()
            }
            await openMacURLs(mediaURLs, startPlayback: startPlayback, environment: environment)
        }
    }

    nonisolated static func comparableMacPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping
    }

    nonisolated static func comparableMacPath(forPath path: String) -> String {
        comparableMacPath(URL(fileURLWithPath: path))
    }

    nonisolated static func isSupportedMacOpenFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return PrimuseConstants.supportedAudioExtensions.contains(ext)
            || PrimuseConstants.supportedStreamDescriptorExtensions.contains(ext)
            || PrimuseConstants.supportedCueSheetExtensions.contains(ext)
            || EmbeddedMediaTrackInventory.isStemFileName(url.lastPathComponent)
    }

    nonisolated static func classifyMacURLsOffMain(
        _ urls: [URL],
        enabledLocalSources: [MusicSource]
    ) -> ClassifiedMacIncomingBatch {
        var resolvedSourceRoots: [ResolvedSourceRoot] = []
        for source in enabledLocalSources {
            if let refs = LocalBookmarkStore.resolveReferences(sourceID: source.id, refreshStaleBookmarks: false), !refs.isEmpty {
                for ref in refs {
                    resolvedSourceRoots.append(ResolvedSourceRoot(
                        source: source,
                        rootPath: comparableMacPath(ref.url),
                        virtualComponent: ref.virtualPathComponent,
                        isDirectory: ref.isDirectory
                    ))
                }
            } else if let basePath = source.basePath, basePath.hasPrefix("/") {
                resolvedSourceRoots.append(ResolvedSourceRoot(
                    source: source,
                    rootPath: comparableMacPath(forPath: basePath),
                    virtualComponent: nil,
                    isDirectory: true
                ))
            }
        }

        var batch = ClassifiedMacIncomingBatch()
        var seenPaths = Set<String>()
        for url in urls where url.isFileURL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let rawValues = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            let targetURL = rawValues?.isSymbolicLink == true ? url.resolvingSymlinksInPath() : url
            let values = rawValues?.isSymbolicLink == true
                ? (try? targetURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]))
                : rawValues

            let compPath = comparableMacPath(targetURL)
            guard seenPaths.insert(compPath).inserted else { continue }

            if values?.isDirectory == true {
                batch.newFolders.append(url)
                continue
            }
            guard values?.isRegularFile == true, isSupportedMacOpenFile(targetURL) else { continue }
            let size = Int64(values?.fileSize ?? 0)
            if let hit = matchInExistingRoots(compPath, roots: resolvedSourceRoots) {
                batch.inSourceMatches.append(ExistingLocalSourceMatch(
                    source: hit.source,
                    relativePath: hit.relativePath,
                    physicalURL: targetURL,
                    fileSize: size
                ))
            } else {
                batch.externalFiles.append((url, size))
            }
        }
        return batch
    }

    nonisolated static func detectLocalFolderOverlap(
        for folderURL: URL,
        in sources: [MusicSource]
    ) -> FolderOverlapMatch? {
        let candidatePath = comparableMacPath(folderURL)
        for source in sources where !source.isDeleted && source.type == .local {
            if LocalImportService.isManagedSource(source) { continue }
            let existingDirs = localDirectoryPaths(for: source)
            guard !existingDirs.isEmpty else { continue }
            if existingDirs.count == 1, existingDirs[0] == candidatePath {
                return FolderOverlapMatch(
                    existingSource: source,
                    kind: .exactDuplicate,
                    candidatePath: candidatePath,
                    existingPath: existingDirs[0]
                )
            }
            for exist in existingDirs {
                if candidatePath == exist || isStrictDescendant(candidatePath, of: exist) {
                    return FolderOverlapMatch(
                        existingSource: source,
                        kind: .coveredByExisting,
                        candidatePath: candidatePath,
                        existingPath: exist
                    )
                }
                if isStrictDescendant(exist, of: candidatePath) {
                    return FolderOverlapMatch(
                        existingSource: source,
                        kind: .coversExisting,
                        candidatePath: candidatePath,
                        existingPath: exist
                    )
                }
            }
        }
        return nil
    }

    nonisolated static func appendExternalFileReferences(
        sourceID: String,
        urls: [URL]
    ) throws -> [(url: URL, sourcePath: String)] {
        let key = localBookmarksV1KeyPrefix + sourceID
        let legacyKey = localBookmarkLegacyKeyPrefix + sourceID
        return try externalBookmarkLock.withLock {
            var stored: [ExternalStoredReference] = []
            if let encoded = UserDefaults.standard.data(forKey: key),
               let decoded = try? JSONDecoder().decode([ExternalStoredReference].self, from: encoded) {
                stored = decoded
            }
            var used = Set(stored.compactMap { $0.virtualPathComponent?.lowercased() })
            var results: [(url: URL, sourcePath: String)] = []
            for url in urls {
                let target = comparableMacPath(url)
                if let idx = stored.indices.first(where: { storedComparablePath(stored[$0]) == target }),
                   let comp = stored[idx].virtualPathComponent {
                    if let refreshed = try? makeSecurityScopedBookmark(for: url) {
                        stored[idx] = ExternalStoredReference(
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
                let raw = url.lastPathComponent
                    .replacingOccurrences(of: "/", with: "_")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let base = raw.isEmpty ? "Track" : raw
                var comp = base
                var suffix = 2
                while !used.insert(comp.lowercased()).inserted {
                    comp = "\(base) (\(suffix))"
                    suffix += 1
                }
                stored.append(ExternalStoredReference(
                    virtualPathComponent: comp,
                    bookmarkData: try makeSecurityScopedBookmark(for: url),
                    isDirectory: false,
                    fileName: url.lastPathComponent,
                    lastKnownPath: target
                ))
                results.append((url, "/\(comp)"))
            }
            let encoded = try JSONEncoder().encode(stored)
            UserDefaults.standard.set(encoded, forKey: key)
            UserDefaults.standard.removeObject(forKey: legacyKey)
            return results
        }
    }

    @MainActor
    static func openMacURLs(_ urls: [URL], startPlayback: Bool = true) async {
        await openMacURLs(urls, startPlayback: startPlayback, environment: .live)
    }

    @MainActor
    static func openMacURLs(
        _ urls: [URL],
        startPlayback: Bool = true,
        environment: MacOpenEnvironment
    ) async {
        let enabledLocal = environment.sourcesStore.sources.filter {
            !$0.isDeleted && $0.isEnabled && $0.type == .local
        }
        let classified = await Task.detached(priority: .userInitiated) {
            classifyMacURLsOffMain(urls, enabledLocalSources: enabledLocal)
        }.value

        if classified.inSourceMatches.isEmpty && classified.newFolders.isEmpty && classified.externalFiles.isEmpty {
            environment.showToast(PMToastItem(
                key: macToastKey,
                message: String(localized: "local_import_reason_unsupported"),
                systemImage: "exclamationmark.circle",
                tone: .error
            ))
            return
        }

        var playedFirst = false
        var scannedSourceIDs = Set<String>()

        // 1. Play immediately if already inside an enabled `.local` source.
        if !classified.inSourceMatches.isEmpty, startPlayback {
            await environment.musicLibrary.whenUsable()
            let reader = await environment.musicLibrary.catalogReaderCaughtUp()
            for match in classified.inSourceMatches {
                let stored = await lookupCatalogSongs(
                    reader: reader,
                    sourceID: match.source.id,
                    relativePath: match.relativePath
                )
                if let first = stored.first {
                    if !playedFirst {
                        playedFirst = true
                        await environment.playSong(first)
                    }
                } else {
                    if scannedSourceIDs.insert(match.source.id).inserted {
                        environment.scanSource(match.source)
                    }
                    if !playedFirst, let format = AudioFormat.from(fileExtension: match.physicalURL.pathExtension) {
                        playedFirst = true
                        let provisional = makeProvisionalSong(
                            sourceID: match.source.id,
                            relativePath: match.relativePath,
                            fileURL: match.physicalURL,
                            format: format,
                            fileSize: match.fileSize
                        )
                        await environment.playSongFromURL(provisional, match.physicalURL)
                    }
                }
            }
        }

        // 2. Add folders as `.local` folder sources (checking overlap off-main first).
        for folderURL in classified.newFolders {
            do {
                let currentSources = environment.sourcesStore.sources
                let overlap = await Task.detached(priority: .userInitiated) {
                    detectLocalFolderOverlap(for: folderURL, in: currentSources)
                }.value
                if let overlap, overlap.kind == .exactDuplicate || overlap.kind == .coveredByExisting {
                    if !overlap.existingSource.isEnabled {
                        environment.sourcesStore.setEnabledOnThisDevice(overlap.existingSource.id, true)
                    }
                    let activeSource = environment.sourcesStore.source(id: overlap.existingSource.id)
                        ?? overlap.existingSource
                    if scannedSourceIDs.insert(activeSource.id).inserted {
                        environment.scanSource(activeSource)
                    }
                    environment.showToast(PMToastItem(
                        key: macToastKey,
                        message: String(format: String(localized: "radio_batch_duplicate_of %@"), activeSource.name),
                        systemImage: "checkmark.circle"
                    ))
                    continue
                }
                let sourceID = UUID().uuidString
                try await Task.detached(priority: .userInitiated) {
                    let accessed = folderURL.startAccessingSecurityScopedResource()
                    defer { if accessed { folderURL.stopAccessingSecurityScopedResource() } }
                    try LocalBookmarkStore.save(sourceID: sourceID, url: folderURL)
                }.value
                let folderName = folderURL.lastPathComponent.isEmpty
                    ? String(localized: "local_folder")
                    : folderURL.lastPathComponent
                let newSource = MusicSource(
                    id: sourceID,
                    name: folderName,
                    type: .local,
                    basePath: folderURL.path,
                    authType: .none,
                    extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local)
                )
                do {
                    try environment.sourcesStore.addDurably(newSource)
                } catch {
                    LocalBookmarkStore.remove(sourceID: sourceID)
                    throw error
                }
                scannedSourceIDs.insert(sourceID)
                environment.scanSource(newSource)
                environment.showToast(PMToastItem(
                    key: macToastKey,
                    message: folderName,
                    systemImage: "folder.badge.plus"
                ))
            } catch {
                environment.showToast(PMToastItem(
                    key: macToastKey,
                    message: error.localizedDescription,
                    systemImage: "exclamationmark.circle",
                    tone: .error
                ))
            }
        }

        // 3. Register external files in dedicated `.local` bookmark source & play immediately.
        if !classified.externalFiles.isEmpty {
            let extSourceID = externalFilesSourceID(
                store: environment.sourcesStore,
                defaultsKey: environment.externalSourceIDDefaultsKey
            )
            do {
                let fileURLs = classified.externalFiles.map(\.url)
                let appended = try await Task.detached(priority: .userInitiated) {
                    let flags = fileURLs.map { $0.startAccessingSecurityScopedResource() }
                    defer {
                        for (url, started) in zip(fileURLs, flags) where started {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    return try appendExternalFileReferences(sourceID: extSourceID, urls: fileURLs)
                }.value
                let source = try ensureExternalFilesSource(
                    id: extSourceID,
                    firstURL: fileURLs[0],
                    store: environment.sourcesStore
                )
                await environment.refreshConnector(extSourceID)
                environment.scanSource(source)
                if startPlayback, !playedFirst,
                   let firstPlayable = appended.first(where: { AudioFormat.from(fileExtension: $0.url.pathExtension) != nil }),
                   let format = AudioFormat.from(fileExtension: firstPlayable.url.pathExtension) {
                    let size = classified.externalFiles.first(where: { $0.url == firstPlayable.url })?.fileSize ?? 0
                    let song = makeProvisionalSong(
                        sourceID: extSourceID,
                        relativePath: firstPlayable.sourcePath,
                        fileURL: firstPlayable.url,
                        format: format,
                        fileSize: size
                    )
                    playedFirst = true
                    await environment.playSongFromURL(song, firstPlayable.url)
                } else if !startPlayback {
                    environment.showToast(PMToastItem(
                        key: macToastKey,
                        message: String(localized: "local_import_done_title"),
                        systemImage: "checkmark.circle"
                    ))
                }
            } catch {
                environment.showToast(PMToastItem(
                    key: macToastKey,
                    message: error.localizedDescription,
                    systemImage: "exclamationmark.circle",
                    tone: .error
                ))
            }
        }
    }

    private nonisolated static func matchInExistingRoots(
        _ fileComparablePath: String,
        roots: [ResolvedSourceRoot]
    ) -> (source: MusicSource, relativePath: String)? {
        var best: (source: MusicSource, relativePath: String, rootLength: Int)?
        for entry in roots {
            if !entry.isDirectory {
                if fileComparablePath == entry.rootPath {
                    let rel = entry.virtualComponent.map { "/\($0)" }
                        ?? "/\((fileComparablePath as NSString).lastPathComponent)"
                    return (entry.source, rel)
                }
                continue
            }
            let prefix = entry.rootPath == "/" ? "/" : entry.rootPath + "/"
            guard fileComparablePath.hasPrefix(prefix) else { continue }
            let suffix = String(fileComparablePath.dropFirst(entry.rootPath == "/" ? 1 : prefix.count))
            let rootPrefix = entry.virtualComponent.map { "/\($0)" } ?? ""
            let rel = "\(rootPrefix)/\(suffix)"
            if entry.rootPath.count > (best?.rootLength ?? -1) {
                best = (entry.source, rel, entry.rootPath.count)
            }
        }
        return best.map { ($0.source, $0.relativePath) }
    }

    private nonisolated static func localDirectoryPaths(for source: MusicSource) -> [String] {
        if let resolved = LocalBookmarkStore.resolveReferences(sourceID: source.id, refreshStaleBookmarks: false),
           !resolved.isEmpty {
            return resolved.filter(\.isDirectory).map { comparableMacPath($0.url) }
        }
        if let basePath = source.basePath, basePath.hasPrefix("/") {
            return [comparableMacPath(forPath: basePath)]
        }
        return []
    }

    private nonisolated static func isStrictDescendant(_ child: String, of parent: String) -> Bool {
        if parent == "/" { return child != "/" && child.hasPrefix("/") }
        return child != parent && child.hasPrefix(parent + "/")
    }

    private nonisolated static func storedComparablePath(_ reference: ExternalStoredReference) -> String? {
        var stale = false
        if let resolved = try? URL(
            resolvingBookmarkData: reference.bookmarkData,
            options: LocalBookmarkStore.bookmarkResolutionOptions,
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) {
            return comparableMacPath(resolved)
        }
        if let lastKnown = reference.lastKnownPath, !lastKnown.isEmpty {
            return comparableMacPath(forPath: lastKnown)
        }
        return nil
    }

    private nonisolated static func makeSecurityScopedBookmark(for url: URL) throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    private static func lookupCatalogSongs(
        reader: LibraryCatalogReader?,
        sourceID: String,
        relativePath: String
    ) async -> [Song] {
        guard let reader else { return [] }
        if let exact = try? await reader.songs(sourceID: sourceID, filePath: relativePath), !exact.isEmpty {
            return exact
        }
        let decomposed = relativePath.decomposedStringWithCanonicalMapping
        if decomposed != relativePath,
           let legacy = try? await reader.songs(sourceID: sourceID, filePath: decomposed), !legacy.isEmpty {
            return legacy
        }
        return []
    }

    @MainActor
    private static func externalFilesSourceID(store: SourcesStore, defaultsKey: String) -> String {
        if let existing = UserDefaults.standard.string(forKey: defaultsKey), !existing.isEmpty {
            if store.source(id: existing)?.isDeleted != true {
                return existing
            }
            LocalBookmarkStore.remove(sourceID: existing)
        }
        let created = UUID().uuidString
        UserDefaults.standard.set(created, forKey: defaultsKey)
        return created
    }

    @MainActor
    private static func ensureExternalFilesSource(
        id: String,
        firstURL: URL,
        store: SourcesStore
    ) throws -> MusicSource {
        if let existing = store.source(id: id), !existing.isDeleted {
            if !existing.isEnabled {
                store.setEnabledOnThisDevice(id, true)
            }
            return store.source(id: id) ?? existing
        }
        let created = MusicSource(
            id: id,
            name: String(localized: "local_import_files_title"),
            type: .local,
            basePath: firstURL.path,
            authType: .none,
            extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local)
        )
        try store.addDurably(created)
        return store.source(id: id) ?? created
    }

    private nonisolated static func makeProvisionalSong(
        sourceID: String,
        relativePath: String,
        fileURL: URL,
        format: AudioFormat,
        fileSize: Int64
    ) -> Song {
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let title = MediaMetadataTextRepair.fileNameTitle(from: stem) ?? stem
        return Song(
            id: LocalFileSource.generateID(sourceID: sourceID, path: relativePath),
            title: title,
            duration: 0,
            fileFormat: format,
            filePath: relativePath,
            sourceID: sourceID,
            fileSize: fileSize
        )
    }
}
#endif
