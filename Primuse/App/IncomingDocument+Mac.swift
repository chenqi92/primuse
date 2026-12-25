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
            _ = ListeningSpaceOpenRequest.shared.handle(url) || PinnedWidgetLinkHandler.handle(url)
        }
    }
}

extension IncomingDocument {
    static let macExternalOpenSourceIDKey = "primuse.macExternalOpenSourceID.v1"
    private static let macToastKey = "macIncomingAudio"
    @MainActor private static var recentMacOpenStamps: [String: ContinuousClock.Instant] = [:]

    @MainActor
    static func openMacBatch(
        _ urls: [URL],
        listeningShare: ListeningShareCoordinator,
        startPlayback: Bool = true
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
            let key = "\(startPlayback):\(url.standardizedFileURL.path)"
            guard recentMacOpenStamps[key] == nil else { continue }
            recentMacOpenStamps[key] = now
            mediaURLs.append(url)
        }
        for shareURL in shareURLs {
            await listeningShare.open(shareURL)
        }
        if !mediaURLs.isEmpty {
            if startPlayback {
                PrimuseAppDelegate.shared?.openMainWindow()
            }
            await openMacURLs(mediaURLs, startPlayback: startPlayback)
        }
    }

    @MainActor
    static func handleDroppedMacSourcesURLs(_ urls: [URL]) -> Bool {
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty else { return false }
        Task { @MainActor in
            await openMacURLs(fileURLs, startPlayback: false)
        }
        return true
    }

    struct ExistingLocalSourceMatch: Sendable {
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
        var resolvedSourceRoots: [(source: MusicSource, rootPath: String, virtualComponent: String?, isDirectory: Bool)] = []
        for source in enabledLocalSources {
            if let refs = LocalBookmarkStore.resolveReferences(sourceID: source.id, refreshStaleBookmarks: false), !refs.isEmpty {
                for ref in refs {
                    resolvedSourceRoots.append((
                        source,
                        LocalBookmarkStore.comparablePath(ref.url),
                        ref.virtualPathComponent,
                        ref.isDirectory
                    ))
                }
            } else if let basePath = source.basePath, basePath.hasPrefix("/") {
                resolvedSourceRoots.append((source, LocalBookmarkStore.comparablePath(forPath: basePath), nil, true))
            }
        }

        var batch = ClassifiedMacIncomingBatch()
        for url in urls where url.isFileURL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let rawValues = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            let targetURL = rawValues?.isSymbolicLink == true ? url.resolvingSymlinksInPath() : url
            let values = rawValues?.isSymbolicLink == true
                ? (try? targetURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]))
                : rawValues

            if values?.isDirectory == true {
                batch.newFolders.append(url)
                continue
            }
            guard values?.isRegularFile == true, isSupportedMacOpenFile(targetURL) else { continue }
            let size = Int64(values?.fileSize ?? 0)
            let compPath = LocalBookmarkStore.comparablePath(targetURL)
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

    private nonisolated static func matchInExistingRoots(
        _ fileComparablePath: String,
        roots: [(source: MusicSource, rootPath: String, virtualComponent: String?, isDirectory: Bool)]
    ) -> (source: MusicSource, relativePath: String)? {
        var best: (source: MusicSource, relativePath: String, rootLength: Int)?
        for entry in roots {
            if !entry.isDirectory {
                if fileComparablePath == entry.rootPath {
                    let rel = entry.virtualComponent.map { "/\($0)" } ?? "/\((fileComparablePath as NSString).lastPathComponent)"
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

    @MainActor
    static func openMacURLs(_ urls: [URL], startPlayback: Bool = true) async {
        let services = AppServices.shared
        let allSources = services.sourcesStore.sources
        let enabledLocal = allSources.filter { !$0.isDeleted && $0.isEnabled && $0.type == .local }
        let classified = await Task.detached(priority: .userInitiated) {
            classifyMacURLsOffMain(urls, enabledLocalSources: enabledLocal)
        }.value

        if classified.inSourceMatches.isEmpty && classified.newFolders.isEmpty && classified.externalFiles.isEmpty {
            PMToastPresenter.shared.show(PMToastItem(
                key: macToastKey,
                message: String(localized: "local_import_reason_unsupported"),
                systemImage: "exclamationmark.circle",
                tone: .error
            ))
            return
        }

        var playedFirst = false

        // 1. Play immediately if already inside an enabled `.local` source.
        if !classified.inSourceMatches.isEmpty, startPlayback {
            await services.musicLibrary.whenUsable()
            let reader = await services.musicLibrary.catalogReaderCaughtUp()
            for match in classified.inSourceMatches {
                let stored = (try? await reader?.songs(sourceID: match.source.id, filePath: match.relativePath)) ?? []
                if let first = stored.first {
                    if !playedFirst {
                        playedFirst = true
                        await services.playerService.play(song: first)
                    }
                } else {
                    services.scanService.scanSource(
                        match.source,
                        sourceManager: services.sourceManager,
                        library: services.musicLibrary,
                        sourceStore: services.sourcesStore,
                        scraperService: services.scraperService
                    )
                    if !playedFirst, let format = AudioFormat.from(fileExtension: match.physicalURL.pathExtension) {
                        playedFirst = true
                        let provisional = makeProvisionalSong(
                            sourceID: match.source.id,
                            relativePath: match.relativePath,
                            fileURL: match.physicalURL,
                            format: format,
                            fileSize: match.fileSize
                        )
                        await services.playerService.play(song: provisional, from: match.physicalURL)
                    }
                }
            }
        }

        // 2. Add folders as `.local` folder sources (checking overlap first).
        for folderURL in classified.newFolders {
            do {
                let selection = try await Task.detached(priority: .userInitiated) {
                    try LocalFileSelection([folderURL])
                }.value
                if let overlap = LocalSourceOverlapPolicy.detectOverlap(for: selection, in: services.sourcesStore.sources),
                   overlap.kind == .exactDuplicate || overlap.kind == .coveredByExisting {
                    services.scanService.scanSource(
                        overlap.existingSource,
                        sourceManager: services.sourceManager,
                        library: services.musicLibrary,
                        sourceStore: services.sourcesStore,
                        scraperService: services.scraperService
                    )
                    PMToastPresenter.shared.show(PMToastItem(
                        key: macToastKey,
                        message: String(format: String(localized: "radio_batch_duplicate_of %@"), overlap.existingSource.name),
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
                try services.sourcesStore.addDurably(newSource)
                services.scanService.scanSource(
                    newSource,
                    sourceManager: services.sourceManager,
                    library: services.musicLibrary,
                    sourceStore: services.sourcesStore,
                    scraperService: services.scraperService
                )
                PMToastPresenter.shared.show(PMToastItem(
                    key: macToastKey,
                    message: folderName,
                    systemImage: "folder.badge.plus"
                ))
            } catch {
                PMToastPresenter.shared.show(PMToastItem(
                    key: macToastKey,
                    message: error.localizedDescription,
                    systemImage: "exclamationmark.circle",
                    tone: .error
                ))
            }
        }

        // 3. Register external files in dedicated `.local` bookmark source & play immediately.
        if !classified.externalFiles.isEmpty {
            let extSourceID = externalFilesSourceID()
            do {
                let fileURLs = classified.externalFiles.map(\.url)
                let appended = try await Task.detached(priority: .userInitiated) {
                    let flags = fileURLs.map { $0.startAccessingSecurityScopedResource() }
                    defer {
                        for (url, started) in zip(fileURLs, flags) where started {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    return try LocalBookmarkStore.appendExternalFileReferences(sourceID: extSourceID, urls: fileURLs)
                }.value
                let source = try ensureExternalFilesSource(id: extSourceID, firstURL: fileURLs[0], store: services.sourcesStore)
                await services.sourceManager.refreshConnector(for: extSourceID, force: true)
                services.scanService.scanSource(
                    source,
                    sourceManager: services.sourceManager,
                    library: services.musicLibrary,
                    sourceStore: services.sourcesStore,
                    scraperService: services.scraperService
                )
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
                    await services.playerService.play(song: song, from: firstPlayable.url)
                } else if !startPlayback {
                    PMToastPresenter.shared.show(PMToastItem(
                        key: macToastKey,
                        message: String(localized: "local_import_done_title"),
                        systemImage: "checkmark.circle"
                    ))
                }
            } catch {
                PMToastPresenter.shared.show(PMToastItem(
                    key: macToastKey,
                    message: error.localizedDescription,
                    systemImage: "exclamationmark.circle",
                    tone: .error
                ))
            }
        }
    }

    private static func externalFilesSourceID() -> String {
        if let existing = UserDefaults.standard.string(forKey: macExternalOpenSourceIDKey), !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString
        UserDefaults.standard.set(created, forKey: macExternalOpenSourceIDKey)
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
