import Foundation
import Observation
import PrimuseKit

/// 有声书的旁路书目与简介加载器（`SpokenWordBookDetailView`、`SpokenWordBookIntroSheet` 共用）：
/// 1. 书所在文件夹里的简介与书目文件（`desc.txt`、`metadata.abs`、`metadata.json`、`metadata.opf`、`reader.txt`：
///    本机文件夹、NAS / 文件协议与网盘目录），或有声书 / 媒体服务器上的书籍元数据；
/// 2. m4b / m4a 文件里的 `ldes` / `desc`：本机文件、已缓存的直接读，其余只按段读标签区，不下载整本；
/// 3. 扫描时存下的各章注释（`SpokenWordBookIntroText.fromChapterComments`）；
/// 4. 顺手核对书籍首章若存的是低清内嵌缩略图（如 300×300），而同目录有高清 `cover.jpg`，升级封面引用。
/// 找到的结果按书记在有界内存里；断网或源暂时离线时不记空结果。
@MainActor
enum SpokenWordBookIntroLoader {
    @Observable
    final class CoverUpgradeTracker {
        var revision: Int = 0
        /// 读到一本书的书目就加一:书架、播放页上的书名和作者跟着换。
        var metadataRevision: Int = 0
    }

    private struct Remembered {
        let bookID: String
        let metadata: SpokenWordBookMetadata?
    }

    private struct LookupOutcome {
        let metadata: SpokenWordBookMetadata?
        let shouldRemember: Bool
    }

    private struct CoverCheckEntry {
        let chapterKey: String
        let upgradedRef: String?
    }

    static let coverUpgrades = CoverUpgradeTracker()
    private static var recent: [Remembered] = []
    private static var inFlight: [String: Task<LookupOutcome, Never>] = [:]
    private static var coverChecks: [CoverCheckEntry] = []
    private static let recentLimit = 24
    private static let coverChecksLimit = 64
    private nonisolated static let maximumCoverBytes = 10 * 1024 * 1024
    private static let isoFormats: Set<AudioFormat> = [.m4a, .mp4, .alac, .m4v, .mov]

    /// 这次运行里找过的结构化书目；没找过返回 nil，找过但没有任何元数据返回 `.some(nil)`。
    static func rememberedMetadata(bookID: String) -> SpokenWordBookMetadata?? {
        _ = coverUpgrades.metadataRevision
        return recent.first { $0.bookID == bookID }.map(\.metadata)
    }

    /// 这次运行里找到的书目,按书 id。给主线程外要写书名的地方（小组件）带走。
    static var rememberedMetadataByBookID: [String: SpokenWordBookMetadata] {
        Dictionary(
            recent.compactMap { entry in entry.metadata.map { (entry.bookID, $0) } }, uniquingKeysWith: { _, last in last }
        )
    }

    /// 这次运行里找过的简介文字；没找过返回 nil，找过但没有简介返回 `.some(nil)`。
    static func remembered(bookID: String) -> String?? {
        rememberedMetadata(bookID: bookID).map { $0?.intro }
    }

    /// 若该书首章原本缓存的是低清内嵌图，且已在同目录发现高清 `cover.jpg`，返回升级后的封面引用。
    static func effectiveCoverReference(for song: Song?) -> String? {
        _ = coverUpgrades.revision
        guard let song else { return nil }
        if let upgraded = coverChecks.first(where: { $0.chapterKey == song.id })?.upgradedRef {
            return upgraded
        }
        return song.coverArtFileName
    }

    static func loadMetadata(bookID: String, songs: [Song]) async -> SpokenWordBookMetadata? {
        if let known = rememberedMetadata(bookID: bookID) { return known }
        let outcome: LookupOutcome
        if let running = inFlight[bookID] {
            outcome = await running.value
        } else {
            let task = Task { @MainActor in await find(songs: songs) }
            inFlight[bookID] = task
            outcome = await task.value
            inFlight[bookID] = nil
        }
        guard !Task.isCancelled else { return outcome.metadata }
        if outcome.shouldRemember {
            recent.removeAll { $0.bookID == bookID }
            recent.append(Remembered(bookID: bookID, metadata: outcome.metadata))
            if recent.count > recentLimit { recent.removeFirst(recent.count - recentLimit) }
            // 正在放的就是这本书时,锁屏、CarPlay 的书名和作者跟书页用同一份书目。
            if outcome.metadata != nil {
                coverUpgrades.metadataRevision &+= 1
                AppServices.shared.playerService.republishSpokenWordNamesIfChanged()
            }
        }
        return outcome.metadata
    }

    /// `songs` 是这本书的章节，按书里的先后；简介文件和内嵌简介只看第一章。
    static func load(bookID: String, songs: [Song]) async -> String? {
        await loadMetadata(bookID: bookID, songs: songs)?.intro
    }

    private static func find(songs: [Song]) async -> LookupOutcome {
        let fromComments = SpokenWordBookIntroText.fromChapterComments(
            songs.prefix(SpokenWordBookIntroText.maximumChapterComments).map(\.comment)
        )
        let fallback = fromComments.map { SpokenWordBookMetadata(intro: $0) }
        guard let first = songs.first else { return LookupOutcome(metadata: fallback, shouldRemember: true) }
        let sourceManager = AppServices.shared.sourceManager
        let localURL = await sourceManager.directLocalFileURL(for: first)

        var collected = SpokenWordBookMetadata()
        if let localURL {
            await upgradeLocalBookCoverIfNeeded(for: first, audioURL: localURL)
            if let localMeta = await detachedMetadata({ sidecarMetadata(nextTo: localURL) }) {
                collected = collected.merging(localMeta)
                if collected.intro != nil {
                    return LookupOutcome(metadata: collected, shouldRemember: true)
                }
            }
        }

        var hadTransientFailure = false
        if localURL == nil, !Task.isCancelled,
           let source = await sourceManager.source(withID: first.sourceID),
           source.isEnabled, !source.isDeleted {
            do {
                if let remote = try await remoteOrServerMetadata(
                    for: first,
                    source: source,
                    sourceManager: sourceManager
                ) {
                    collected = collected.merging(remote)
                    if collected.intro != nil {
                        return LookupOutcome(metadata: collected, shouldRemember: true)
                    }
                }
            } catch is CancellationError {
                let merged = collected.merging(fallback)
                return LookupOutcome(metadata: merged.isEmpty ? nil : merged, shouldRemember: false)
            } catch {
                hadTransientFailure = true
                plog("SpokenWordBookIntroLoader: source metadata read failed (\(source.type.rawValue)): \(error.localizedDescription)")
            }
        }

        if collected.intro == nil, isoFormats.contains(first.fileFormat), !first.isStreamDescriptor,
           ServerPagedBookReference.fromCatalogEntry(sourceID: first.sourceID, filePath: first.filePath) == nil,
           !Task.isCancelled {
            do {
                if let embedded = try await embeddedDescription(of: first, localURL: localURL, sourceManager: sourceManager) {
                    collected = collected.merging(SpokenWordBookMetadata(intro: embedded))
                    return LookupOutcome(metadata: collected, shouldRemember: true)
                }
            } catch is CancellationError {
                let merged = collected.merging(fallback)
                return LookupOutcome(metadata: merged.isEmpty ? nil : merged, shouldRemember: false)
            } catch {
                hadTransientFailure = true
                plog("SpokenWordBookIntroLoader: embedded description read failed: \(error.localizedDescription)")
            }
        }

        let finalMetadata = collected.merging(fallback)
        return LookupOutcome(
            metadata: finalMetadata.isEmpty ? nil : finalMetadata,
            shouldRemember: !hadTransientFailure
        )
    }

    /// 书所在本机文件夹里的简介文字；在 CD1、Disc 2 这类分碟文件夹里时也看上一层。
    nonisolated static func sidecarIntro(nextTo audioURL: URL) -> String? {
        sidecarMetadata(nextTo: audioURL)?.intro
    }

    /// 书所在本机文件夹里的结构化书目（同时合并 `desc.txt`、`metadata.abs` / `metadata.json` / `metadata.opf` 与 `reader.txt`）。
    nonisolated static func sidecarMetadata(nextTo audioURL: URL) -> SpokenWordBookMetadata? {
        let folder = audioURL.deletingLastPathComponent()
        var folders = [folder]
        if DiscFolderPolicy.isDiscFolderName(folder.lastPathComponent) {
            folders.append(folder.deletingLastPathComponent())
        }
        var merged = SpokenWordBookMetadata()
        for directory in folders {
            for (url, name) in localMetadataCandidates(in: directory) {
                let lower = name.lowercased()
                if lower == "reader.txt", !merged.narrators.isEmpty { continue }
                let isStructured = SpokenWordBookIntroText.structuredMetadataFileNames.contains(lower)
                if !isStructured, lower != "reader.txt", merged.intro != nil { continue }
                if isStructured, merged.intro != nil, merged.subtitle != nil,
                   !merged.authors.isEmpty, !merged.narrators.isEmpty {
                    continue
                }
                guard let data = readLocalSidecarData(at: url),
                      let parsed = SpokenWordBookIntroText.sidecarMetadata(data, fileName: name) else { continue }
                merged = merged.merging(parsed)
                if merged.intro != nil, merged.subtitle != nil,
                   !merged.authors.isEmpty, !merged.narrators.isEmpty {
                    return merged
                }
            }
            if !merged.isEmpty { return merged }
        }
        return merged.isEmpty ? nil : merged
    }

    private nonisolated static func localMetadataCandidates(in directory: URL) -> [(url: URL, name: String)] {
        if let rawEntries = try? FileManager.default.contentsOfDirectory(atPath: directory.path), !rawEntries.isEmpty {
            let logicalNames = rawEntries.map(unwrappedUbiquitousFileName)
            let indices = SpokenWordBookIntroText.orderedSidecarIndices(in: logicalNames)
                + SpokenWordBookIntroText.orderedStructuredMetadataIndices(in: logicalNames)
                + SpokenWordBookIntroText.orderedNarratorIndices(in: logicalNames)
            var seen: Set<String> = []
            return indices.compactMap { index in
                let name = logicalNames[index]
                guard seen.insert(name).inserted else { return nil }
                return (directory.appendingPathComponent(name), name)
            }
        }
        let allNames = SpokenWordBookIntroText.sidecarFileNames + SpokenWordBookIntroText.narratorFileNames
        return allNames.map { (directory.appendingPathComponent($0), $0) }
    }

    private nonisolated static func unwrappedUbiquitousFileName(_ name: String) -> String {
        let suffix = ".icloud"
        guard name.hasPrefix("."), name.hasSuffix(suffix), name.count > suffix.count + 1 else { return name }
        return String(name.dropFirst().dropLast(suffix.count))
    }

    private nonisolated static func readLocalSidecarData(at url: URL) -> Data? {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            guard size > 0, size <= SpokenWordBookIntroText.maximumSidecarBytes else { return nil }
        }
        if let data = try? Data(contentsOf: url) {
            return (!data.isEmpty && data.count <= SpokenWordBookIntroText.maximumSidecarBytes) ? data : nil
        }
        guard UbiquitousPlaybackFile.isEvictedPlaceholder(url)
                || LocalCloudStoragePathPolicy.isCloudBackedPath(url.path) else {
            return nil
        }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        var coordinatedData: Data?
        var coordinatorError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinatorError) { coordinatedURL in
            if let size = (try? coordinatedURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
               size <= 0 || size > SpokenWordBookIntroText.maximumSidecarBytes {
                return
            }
            if let data = try? Data(contentsOf: coordinatedURL),
               !data.isEmpty, data.count <= SpokenWordBookIntroText.maximumSidecarBytes {
                coordinatedData = data
            }
        }
        return coordinatorError == nil ? coordinatedData : nil
    }

    private static func remoteOrServerMetadata(
        for song: Song,
        source: MusicSource,
        sourceManager: SourceManager
    ) async throws -> SpokenWordBookMetadata? {
        if source.type.supportsFolderRescan, source.type != .local,
           !song.isStreamDescriptor, !song.filePath.isEmpty {
            return try await remoteSidecarMetadata(for: song, source: source, sourceManager: sourceManager)
        }
        if source.type == .audiobookshelf {
            let connector = try await sourceManager.connectorForSong(song)
            if let provider = connector as? any ServerBookIntroConnector {
                return try await provider.bookMetadata(for: song.filePath)
            }
            return nil
        }
        if LibraryInsightWriteback.isMediaServer(source.type) {
            let connector = try await sourceManager.connectorForSong(song)
            if let provider = connector as? any LibraryInsightServerConnector,
               let overview = try await provider.collectionOverview(.album, for: song),
               let cleaned = SpokenWordBookIntroText.cleaned(overview) {
                return SpokenWordBookMetadata(intro: cleaned)
            }
            return nil
        }
        if source.type.isSubsonicFamily, let albumTitle = song.albumTitle, !albumTitle.isEmpty {
            let connector = try await sourceManager.connectorForSong(song)
            if let reader = connector as? any ServerInsightReadingConnector,
               let overview = try await reader.serverInsightOverview(.album, subjectName: albumTitle, for: song),
               let cleaned = SpokenWordBookIntroText.cleaned(LastFmLibraryInsight.plainText(overview)) {
                return SpokenWordBookMetadata(intro: cleaned)
            }
            return nil
        }
        return nil
    }

    private static func remoteSidecarMetadata(
        for song: Song,
        source: MusicSource,
        sourceManager: SourceManager
    ) async throws -> SpokenWordBookMetadata? {
        let connector = try await sourceManager.auxiliaryConnector(for: song)
        let directories: [String]
        if source.type.usesOpaqueDirectoryIdentifiers {
            guard let resolver = connector as? any LyricsSidecarTargetResolving else { return nil }
            let container = try await resolver.lyricsSidecarTarget(
                for: song,
                request: .catalog(for: song)
            ).containerPath
            directories = [container]
        } else {
            let rawDirectory = (song.filePath as NSString).deletingLastPathComponent
            let directory = rawDirectory.isEmpty ? "/" : rawDirectory
            var candidates = [directory]
            if let parent = DiscFolderPolicy.parentDirectory(ofDiscFolder: directory) {
                candidates.append(parent)
            }
            directories = candidates
        }

        var merged = SpokenWordBookMetadata()
        var checkedRemoteCover = false
        for (position, directory) in directories.enumerated() {
            try Task.checkCancellation()
            let listed: [RemoteFileItem]
            if position == 0 {
                listed = try await connector.listFiles(at: directory)
            } else {
                guard let parentFiles = try? await connector.listFiles(at: directory) else { continue }
                listed = parentFiles
            }
            let files = listed.filter { !$0.isDirectory }
            if !checkedRemoteCover {
                if await upgradeRemoteBookCoverIfNeeded(for: song, files: files, connector: connector) {
                    checkedRemoteCover = true
                }
            }

            let names = files.map(\.name)
            let indices = SpokenWordBookIntroText.orderedSidecarIndices(in: names)
                + SpokenWordBookIntroText.orderedStructuredMetadataIndices(in: names)
                + SpokenWordBookIntroText.orderedNarratorIndices(in: names)
            var visited: Set<Int> = []
            for index in indices where visited.insert(index).inserted {
                try Task.checkCancellation()
                let item = files[index]
                let lower = item.name.lowercased()
                if lower == "reader.txt", !merged.narrators.isEmpty { continue }
                let isStructured = SpokenWordBookIntroText.structuredMetadataFileNames.contains(lower)
                if !isStructured, lower != "reader.txt", merged.intro != nil { continue }
                if isStructured, merged.intro != nil, merged.subtitle != nil,
                   !merged.authors.isEmpty, !merged.narrators.isEmpty {
                    continue
                }
                guard item.size >= 0,
                      item.size <= Int64(SpokenWordBookIntroText.maximumSidecarBytes) else { continue }
                let requestedLength = item.size > 0 ? item.size : Int64(SpokenWordBookIntroText.maximumSidecarBytes)
                let data: Data
                do {
                    data = try await connector.fetchMetadataRange(
                        path: item.path,
                        offset: 0,
                        length: requestedLength
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if item.size == 0 { continue }
                    throw error
                }
                let fileName = item.name
                if let parsed = await detachedMetadata({
                    SpokenWordBookIntroText.sidecarMetadata(data, fileName: fileName)
                }) {
                    merged = merged.merging(parsed)
                }
            }
            if !merged.isEmpty { return merged }
        }
        return merged.isEmpty ? nil : merged
    }

    // MARK: - 已入库低清内嵌封面的按需高清目录图升级

    private static func rememberCoverCheck(chapterKey: String, upgradedRef: String?) {
        coverChecks.removeAll { $0.chapterKey == chapterKey }
        coverChecks.append(CoverCheckEntry(chapterKey: chapterKey, upgradedRef: upgradedRef))
        if coverChecks.count > coverChecksLimit {
            coverChecks.removeFirst(coverChecks.count - coverChecksLimit)
        }
    }

    private static func needsFolderCoverUpgradeCheck(for song: Song) -> (needsCheck: Bool, embeddedData: Data?) {
        guard !coverChecks.contains(where: { $0.chapterKey == song.id }),
              StoredArtworkOrigin.resolve(song.coverArtFileName) == .embedded else {
            return (false, nil)
        }
        rememberCoverCheck(chapterKey: song.id, upgradedRef: nil)
        let existing = MetadataAssetStore.shared.displayCoverData(songID: song.id, reference: song.coverArtFileName)
        if let shortSide = SourceImageCoverPrecedencePolicy.shortPixelSide(of: existing),
           shortSide >= SourceImageCoverPrecedencePolicy.minimumHighResolutionShortSide {
            return (false, nil)
        }
        return (true, existing)
    }

    private static func upgradeLocalBookCoverIfNeeded(for song: Song, audioURL: URL) async {
        let check = needsFolderCoverUpgradeCheck(for: song)
        guard check.needsCheck else { return }
        let embeddedData = check.embeddedData
        let albumTitle = song.albumTitle
        guard let folderData = await Task.detached(priority: .utility, operation: { () -> Data? in
            guard let coverURL = SidecarMetadataLoader.findCoverArt(for: audioURL, albumTitle: albumTitle),
                  let size = (try? coverURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                  size > 0, size <= maximumCoverBytes,
                  let data = try? Data(contentsOf: coverURL),
                  SourceImageCoverPrecedencePolicy.prefersFolderCoverOverEmbedded(
                      embeddedData: embeddedData,
                      folderData: data
                  ) else { return nil }
            return data
        }).value else { return }
        await installUpgradedCover(folderData, for: song)
    }

    private static func upgradeRemoteBookCoverIfNeeded(
        for song: Song,
        files: [RemoteFileItem],
        connector: any MusicSourceConnector
    ) async -> Bool {
        let check = needsFolderCoverUpgradeCheck(for: song)
        guard check.needsCheck else { return true }
        guard let coverItem = SidecarHintResolver.DirectoryIndex(files).folderCover(),
              coverItem.size > 0,
              coverItem.size <= Int64(maximumCoverBytes),
              !SourceArtworkPolicy.shouldIgnoreGenericFolderCover(ref: coverItem.path, filePath: song.filePath) else {
            return false
        }
        guard let folderData = try? await connector.fetchMetadataRange(
            path: coverItem.path,
            offset: 0,
            length: coverItem.size
        ) else { return false }
        let embeddedData = check.embeddedData
        let prefersFolder = await Task.detached(priority: .utility) {
            SourceImageCoverPrecedencePolicy.prefersFolderCoverOverEmbedded(
                embeddedData: embeddedData,
                folderData: folderData
            )
        }.value
        guard prefersFolder else { return true }
        await installUpgradedCover(folderData, for: song)
        return true
    }

    private static func installUpgradedCover(_ data: Data, for song: Song) async {
        guard let newRef = await MetadataAssetStore.shared.storeAttributedCover(
            data,
            songID: song.id,
            origin: .sidecar
        ) else { return }
        rememberCoverCheck(chapterKey: song.id, upgradedRef: newRef)
        coverUpgrades.revision &+= 1
        CachedArtworkView.invalidateCache(forSongs: [song])
    }

    private static func embeddedDescription(
        of song: Song, localURL: URL?, sourceManager: SourceManager
    ) async throws -> String? {
        var fileURL = localURL
        if fileURL == nil { fileURL = await sourceManager.cachedURLForBackgroundRead(for: song) }
        if let fileURL {
            return await detached {
                guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else { return nil }
                return EmbeddedTagMetadataParser.isoBookDescription(head: data).flatMap(SpokenWordBookIntroText.cleaned)
            }
        }
        guard song.fileSize > 0 else { return nil }
        let reader = try await sourceManager.metadataRangeReader(for: song)
        let fetch: @Sendable (Int64, Int64) async throws -> Data = { offset, length in
            try await SpeculativeRangeRead.withBoundedResponses(requestedLength: length) {
                try await reader.fetch(offset: offset, length: length, intent: .bulkBounded)
            }
        }
        let head = try await fetch(0, min(Int64(RemoteMetadataReadPolicy.initialHeadByteCount), song.fileSize))
        guard let tags = try await ISOBaseMediaRangeReader.read(head: head, fileSize: song.fileSize, fetch: fetch) else {
            return nil
        }
        return await detached {
            EmbeddedTagMetadataParser.isoBookDescription(head: tags).flatMap(SpokenWordBookIntroText.cleaned)
        }
    }

    private static func detached(_ work: @escaping @Sendable () -> String?) async -> String? {
        await Task.detached(priority: .userInitiated, operation: work).value
    }

    private static func detachedMetadata(_ work: @escaping @Sendable () -> SpokenWordBookMetadata?) async -> SpokenWordBookMetadata? {
        await Task.detached(priority: .userInitiated, operation: work).value
    }
}
