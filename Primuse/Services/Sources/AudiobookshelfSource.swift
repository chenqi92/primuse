import Foundation
import PrimuseKit

protocol ServerPodcastNotesConnector: MusicSourceConnector {
    func podcastNotes(for path: String) async throws -> String?
}

protocol ServerBookIntroConnector: MusicSourceConnector {
    func bookMetadata(for path: String) async throws -> SpokenWordBookMetadata?
    func bookIntro(for path: String) async throws -> String?
}

extension ServerBookIntroConnector {
    func bookIntro(for path: String) async throws -> String? {
        try await bookMetadata(for: path)?.intro
    }
}

extension AudiobookshelfSource: ServerPodcastNotesConnector {
    func podcastNotes(for path: String) async throws -> String? {
        guard let reference = AudiobookshelfAPIProtocol.trackReference(from: path),
              case .episode(let episodeID) = reference.kind else { return nil }
        let item = try await catalogItem(id: reference.itemID)
        return item?.episodes.first { $0.id == episodeID }?.showNotes
    }
}

extension AudiobookshelfSource: ServerBookIntroConnector {
    private static func catalogBookMetadata(from item: AudiobookshelfCatalogItem) -> SpokenWordBookMetadata {
        SpokenWordBookMetadata(
            title: item.title,
            subtitle: item.subtitle,
            authors: item.authors,
            narrators: item.narrators,
            publishedYear: item.publishedYear,
            genres: item.genres,
            intro: item.description.flatMap(SpokenWordBookIntroText.cleaned)
        )
    }

    func bookMetadata(for path: String) async throws -> SpokenWordBookMetadata? {
        let itemID: String
        let trackKind: AudiobookshelfAPIProtocol.TrackKind?
        if let reference = AudiobookshelfAPIProtocol.trackReference(from: path),
           case .file = reference.kind {
            itemID = reference.itemID
            trackKind = reference.kind
        } else if let catalog = AudiobookshelfAPIProtocol.catalogEntryReference(from: path),
                  catalog.kind == .book {
            itemID = catalog.itemID
            trackKind = nil
        } else {
            return nil
        }
        if let cached = recentItems.item(for: itemID), cached.listsLibraryFiles {
            let meta = Self.catalogBookMetadata(from: cached)
            if meta.intro != nil, !meta.authors.isEmpty {
                return meta
            }
        }
        try await connect()
        let resolved = try await transcriptItem(id: itemID)
        guard let item = resolved.item else { return nil }
        var metadata = Self.catalogBookMetadata(from: item)
        guard !item.isSingleFileItem,
              metadata.intro == nil || metadata.subtitle == nil || metadata.authors.isEmpty || metadata.narrators.isEmpty else {
            return metadata.isEmpty ? nil : metadata
        }
        let audioDirectory = (trackKind.flatMap { item.audioFile(for: $0) } ?? item.audioFiles.first).map {
            AudiobookshelfLibraryFile(ino: $0.ino, fileName: $0.fileName ?? "", relPath: $0.relPath).directory
        } ?? ""
        var folders = [audioDirectory]
        if !audioDirectory.isEmpty { folders.append("") }
        for folder in folders {
            let candidates = item.libraryFiles.filter {
                $0.directory.compare(folder, options: [.caseInsensitive]) == .orderedSame
            }
            let names = candidates.map(\.fileName)
            var visited: Set<Int> = []
            let ordered = SpokenWordBookIntroText.orderedSidecarIndices(in: names)
                + SpokenWordBookIntroText.orderedStructuredMetadataIndices(in: names)
                + SpokenWordBookIntroText.orderedNarratorIndices(in: names)
            for index in ordered where visited.insert(index).inserted {
                if metadata.intro != nil, metadata.subtitle != nil,
                   !metadata.authors.isEmpty, !metadata.narrators.isEmpty {
                    break
                }
                let file = candidates[index]
                let lower = file.fileName.lowercased()
                if lower == "reader.txt", !metadata.narrators.isEmpty { continue }
                if !SpokenWordBookIntroText.structuredMetadataFileNames.contains(lower),
                   lower != "reader.txt", metadata.intro != nil {
                    continue
                }
                guard file.size > 0,
                      file.size <= Int64(SpokenWordBookIntroText.maximumSidecarBytes),
                      let data = try await client.libraryFileData(
                          itemID: item.id,
                          ino: file.ino,
                          maximumBytes: SpokenWordBookIntroText.maximumSidecarBytes
                      ),
                      let parsed = SpokenWordBookIntroText.sidecarMetadata(data, fileName: file.fileName) else {
                    continue
                }
                metadata = metadata.merging(parsed)
            }
        }
        return metadata.isEmpty ? nil : metadata
    }
}

extension RoutedAudiobookshelfConnector: ServerBookIntroConnector {
    func bookMetadata(for path: String) async throws -> SpokenWordBookMetadata? {
        try await routing.withRead { connector in
            try await (connector as? any ServerBookIntroConnector)?.bookMetadata(for: path)
        }
    }
}

/// Audiobookshelf(有声书 / 播客服务器)的只读整库 connector。
///
/// 服务器里只有书库和播客库,没有音乐:源类型本身就把全部内容归到有声
/// (`MusicSourceType.declaredListeningContentKind`),不靠流派或目录标签。
/// 书的每个音频文件、播客的每一集各是一首歌,归书规则按「专辑 = 书名、专辑艺术家 = 作者」合回一本。
actor AudiobookshelfSource: RefreshingMetadataSongConnector, ServerLibraryListingConnector {
    let sourceID: String

    let client: AudiobookshelfServiceClient
    let session: URLSession
    private let serverBaseURL: URL?
    private let audioCacheDirectory: URL
    private let excludedLibraryIDs: Set<String>
    private var connected = false
    private var verifiedRouteGeneration: UInt64?
    /// Set by `scanSongs` when the catalogue moved while it was being paged.
    private var catalogDriftInLastWalk = false
    var observedLibraries: [ServerLibraryDescriptor]?
    /// 章节、进度换算、文字稿要用的条目只留最近用过的几个(有上限,见 `AudiobookshelfRecentItems`);走查不往里放,没有的用到时再取一次。
    var recentItems = AudiobookshelfRecentItems()
    var progressReader = AudiobookshelfProgressReader()
    var eventHints: Set<String> = []
    /// 服务端给不出来、扫描跳过的书。
    let unreadBooks: AudiobookshelfUnreadBooks
    /// 分页走查的布局与精简清单缓存(见 `AudiobookshelfSource+CatalogPaging.swift`)。
    let catalogPaging: AudiobookshelfCatalogPaging.Configuration
    var catalogLayout: AudiobookshelfCatalogLayout?
    var catalogTrackTotal: (revision: String, total: Int?)?
    /// 为找文字稿向服务端重新取过条目的时刻(#461)。音频旁边没登记文字稿的书隔一阵才再取一次。
    private var transcriptItemFetchedAt: [String: Date] = [:]

    init(
        sourceID: String,
        host: String,
        port: Int?,
        useSSL: Bool,
        basePath: String?,
        username: String,
        secret: String,
        authType: SourceAuthType,
        alternateTLSValidationHostname: String? = nil,
        excludedLibraryIDs: Set<String> = [],
        sessionPersistence: SourceLoginSessionStore.Persistence = .localKeychain,
        transport: AudiobookshelfRequestTransport? = nil,
        catalogPaging: AudiobookshelfCatalogPaging.Configuration = .standard
    ) {
        self.sourceID = sourceID
        self.unreadBooks = AudiobookshelfUnreadBooks(sourceID: sourceID)
        self.excludedLibraryIDs = excludedLibraryIDs
        self.catalogPaging = catalogPaging
        self.serverBaseURL = AudiobookshelfAPIProtocol.serverBaseURL(
            host: host,
            port: port,
            useSSL: useSSL,
            basePath: basePath
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(
            configuration: configuration,
            delegate: SmartSSLDelegate(
                redirectPolicy: .sameEndpoint,
                alternateServerTrustHostname: alternateTLSValidationHostname,
                alternateServerTrustEndpoint: NetworkEndpointIdentity(
                    scheme: useSSL ? "https" : "http",
                    host: host,
                    port: port
                )
            ),
            delegateQueue: nil
        )
        self.session = session
        self.client = AudiobookshelfServiceClient(
            sourceID: sourceID,
            host: host,
            port: port,
            useSSL: useSSL,
            basePath: basePath,
            username: username,
            secret: secret,
            authType: authType,
            transport: transport ?? AudiobookshelfRequestTransport(
                data: { try await TrustedHTTPTransport.data(for: $0, session: session) },
                download: { try await TrustedHTTPTransport.download(for: $0, session: session) },
                restartPatience: AudiobookshelfRequestTransport.usualRestart
            ),
            sessionPersistence: transport == nil ? sessionPersistence : .none
        )
        let root = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        self.audioCacheDirectory = root
            .appendingPathComponent("primuse_audio_cache", isDirectory: true)
            .appendingPathComponent(sourceID, isDirectory: true)
        try? FileManager.default.createDirectory(
            at: audioCacheDirectory,
            withIntermediateDirectories: true
        )
    }

    deinit { session.invalidateAndCancel() }

    func connect() async throws {
        let routeGeneration = await SourceConnectionRuntime.shared.routeGeneration()
        if connected, !SourceSessionRouteValidation.needsRevalidation(
            verifiedGeneration: verifiedRouteGeneration,
            currentGeneration: routeGeneration
        ) { return }
        do {
            _ = try await client.validateConnection()
            connected = true
            verifiedRouteGeneration = routeGeneration
            await MainActor.run { SourceAuthAlert.clear(sourceID: sourceID) }
        } catch {
            if let serviceError = error as? AudiobookshelfServiceError,
               serviceError == .authenticationFailed || serviceError == .missingCredential {
                let message = PMString("error.audiobookshelf.authenticationFailed")
                await MainActor.run {
                    SourceAuthAlert.report(sourceID: sourceID, message: message)
                }
            }
            throw error
        }
    }

    func disconnect() async {
        connected = false
        verifiedRouteGeneration = nil
        recentItems.removeAll()
        progressReader = AudiobookshelfProgressReader()
        eventHints.removeAll()
        catalogLayout = nil
        catalogTrackTotal = nil
        await client.invalidateSession()
    }

    // MARK: - Libraries

    func scannedLibraries() async throws -> [AudiobookshelfLibrary] {
        try await client.libraries().filter {
            $0.mediaType != .other && !excludedLibraryIDs.contains($0.id)
        }
    }

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        try await connect()
        guard path == "/" || path.isEmpty else { return [] }
        return try await scannedLibraries().map { library in
            RemoteFileItem(
                name: library.name,
                path: "/libraries/\(library.id)/\(library.name.replacingOccurrences(of: "/", with: " - "))",
                isDirectory: true,
                size: 0,
                modifiedDate: nil
            )
        }
    }

    func fetchServerLibraries() async throws -> [ServerLibraryDescriptor] {
        try await connect()
        return try await client.libraries()
            .filter { $0.mediaType != .other }
            .map(\.descriptor)
    }

    func takeObservedServerLibraries() async -> [ServerLibraryDescriptor]? {
        defer { observedLibraries = nil }
        return observedLibraries
    }

    // MARK: - Catalogue

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        try await connect()
        let libraries = try await scannedLibraries()
        recentItems.removeAll()
        catalogLayout = nil
        progressReader = AudiobookshelfProgressReader()
        observedLibraries = libraries.map(\.descriptor)
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    for library in libraries {
                        try await self.walkLibrary(library, continuation: continuation)
                    }
                    continuation.finish()
                } catch {
                    Task.isCancelled
                        ? continuation.finish()
                        : continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }

    private func walkLibrary(
        _ library: AudiobookshelfLibrary,
        continuation: AsyncThrowingStream<ConnectorScannedSong, Error>.Continuation
    ) async throws {
        let pageSize = AudiobookshelfServiceClient.pageSize
        var page = 0
        var received = 0
        var walk = CatalogWalkDriftTracker()
        defer {
            if walk.driftObserved {
                catalogDriftInLastWalk = true
                plog("↻ audiobookshelf library \(library.id): catalogue moved during the walk")
            }
            plog("📚 audiobookshelf library \(library.id): walked \(walk.admittedCount) book/show item(s), server reported \(walk.reportedTotal.map(String.init) ?? "no total")")
        }
        while true {
            try Task.checkCancellation()
            let block = try await client.libraryItemBlock(libraryID: library.id, blockIndex: page, blockSize: pageSize)
            walk.observeTotal(block.total)
            guard block.rows.count <= pageSize else {
                throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.invalidPageCount"))
            }
            if block.rows.isEmpty {
                _ = walk.isFinished(offset: received, rawCount: 0, pageSize: pageSize)
                break
            }
            let previousCount = walk.admittedCount
            for item in block.rows {
                try Task.checkCancellation()
                guard walk.admit(item.id) else { continue }
                for scanned in scannedSongs(for: item, in: library, signature: item.catalogSignature(in: library)) {
                    continuation.yield(scanned)
                }
            }
            received += block.rows.count
            if walk.admittedCount == previousCount {
                walk.markStalled()
                break
            }
            guard SubsonicCatalogPagingPolicy.isWithinSongLimit(received) else {
                throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.pageOverflow"))
            }
            if walk.isFinished(offset: received, rawCount: block.rows.count, pageSize: pageSize) { break }
            page += 1
        }
    }

    /// 一个条目对应一条书籍/节目级代表行(不展开单集),整库走查、分页走查与增量刷新共用,带同样的目录层级。
    func scannedSongs(for item: AudiobookshelfCatalogItem, in library: AudiobookshelfLibrary, signature: String? = nil) -> [ConnectorScannedSong] {
        let location = libraryFolderLocation(for: item, library: library)
        let effectiveSignature = signature ?? item.catalogSignature(in: library)
        let songs = item.catalogBookEntries(sourceID: sourceID, libraryID: library.id, signature: effectiveSignature)
        return songs.map { original in
            var song = original
            if song.serverLibraryID == nil { song.serverLibraryID = library.id }
            let suffix = (song.filePath as NSString).pathExtension
            return ConnectorScannedSong(
                song: song,
                displayName: suffix.isEmpty ? song.title : "\(song.title).\(suffix)",
                titleMetadataInspected: true,
                folderLocation: location
            )
        }
    }

    private func libraryFolderLocation(
        for item: AudiobookshelfCatalogItem,
        library: AudiobookshelfLibrary
    ) -> ConnectorLibraryFolderLocation {
        var fallback: [ConnectorLibraryFolderComponent] = []
        if item.mediaType == .book, let author = item.authors.first {
            let identity = item.authorIDs.first ?? ConnectorLibraryFolderHierarchy.stableNameIdentity(author)
            fallback.append(
                ConnectorLibraryFolderComponent(
                    stableID: "author:\(identity)",
                    displayName: item.authors.joined(separator: ", ")
                )
            )
        }
        fallback.append(
            ConnectorLibraryFolderComponent(stableID: "item:\(item.id)", displayName: item.title)
        )
        return ConnectorLibraryFolderHierarchy.location(
            rootStableID: "audiobookshelf:library:\(library.id)",
            rootDisplayName: library.name,
            providerFilePath: nil,
            fallbackComponents: fallback
        )
    }

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        let songs = try await scanSongs(from: path)
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    for try await scanned in songs {
                        continuation.yield(
                            RemoteFileItem(
                                name: scanned.displayName,
                                path: scanned.song.filePath,
                                isDirectory: false,
                                size: scanned.song.fileSize,
                                modifiedDate: scanned.song.lastModified,
                                revision: scanned.song.revision
                            )
                        )
                    }
                    continuation.finish()
                } catch {
                    Task.isCancelled
                        ? continuation.finish()
                        : continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }

    /// 最近用过的条目,没有就向服务端取一次(章节与进度换算要文件布局)。
    func catalogItem(id: String) async throws -> AudiobookshelfCatalogItem? {
        if let cached = recentItems.item(for: id) { return cached }
        try await connect()
        let item = try await client.item(id: id)
        if let item { recentItems.insert(item) }
        return item
    }

    // MARK: - Media

    func streamingURL(for path: String) async throws -> URL? {
        // 原始文件要 Authorization 头,iOS/macOS 走 Range/localURL 通道。
        nil
    }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        // 只有章节本身有数据;旁边的文字稿经 `readServerLyrics` 按服务端登记的文件读。
        guard AudiobookshelfAPIProtocol.trackReference(from: path) != nil else {
            throw SourceError.fileNotFound(path)
        }
        try await connect()
        return try await client.fetchRange(trackPath: path, offset: offset, length: length)
    }

    func localURL(for path: String) async throws -> URL {
        guard AudiobookshelfAPIProtocol.trackReference(from: path) != nil else {
            throw SourceError.fileNotFound(path)
        }
        let suffix = (path as NSString).pathExtension
        let target = audioCacheDirectory.appendingPathComponent(
            CacheFileNamePolicy.make(
                path: path,
                preferredExtension: suffix.isEmpty ? "bin" : suffix
            )
        )
        if FileManager.default.fileExists(atPath: target.path) { return target }

        try await connect()
        let temporaryURL = try await client.downloadTrack(trackPath: path)
        if FileManager.default.fileExists(atPath: target.path) {
            try? FileManager.default.removeItem(at: temporaryURL)
            return target
        }
        try FileManager.default.moveItem(at: temporaryURL, to: target)
        return target
    }

    /// 删歌：服务器删掉书里的这个音频文件（或播客的这一集）连同磁盘上的文件。
    /// 按名字猜的歌词、封面 sidecar 不是服务器上的文件，当作不存在，不发请求。
    func deleteFile(at path: String) async throws {
        guard let reference = AudiobookshelfAPIProtocol.trackReference(from: path) else {
            throw SourceError.fileNotFound(path)
        }
        try await connect()
        switch try await client.deleteTrack(reference: reference) {
        case .deleted:
            break
        case .notPermitted:
            throw MusicServerDeletionError.notPermitted(.audiobookshelf)
        }
        recentItems.remove(id: reference.itemID)
        progressReader = AudiobookshelfProgressReader()
        let suffix = (path as NSString).pathExtension
        try? FileManager.default.removeItem(at: audioCacheDirectory.appendingPathComponent(
            CacheFileNamePolicy.make(path: path, preferredExtension: suffix.isEmpty ? "bin" : suffix)
        ))
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        let local = try await localURL(for: path)
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    let handle = try FileHandle(forReadingFrom: local)
                    defer { try? handle.close() }
                    while true {
                        try Task.checkCancellation()
                        let data = try handle.read(upToCount: 64 * 1_024) ?? Data()
                        if data.isEmpty { break }
                        continuation.yield(data)
                    }
                    continuation.finish()
                } catch {
                    Task.isCancelled
                        ? continuation.finish()
                        : continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }

    func imageURL(for path: String) async throws -> URL? { nil }

    func fetchArtworkData(for reference: String, maximumBytes: Int, purpose: ArtworkFetchPurpose) async throws -> Data? {
        try await connect()
        return try await client.coverData(reference: reference, maximumBytes: maximumBytes)
    }
}

extension AudiobookshelfSource: ServerCatalogChangeDetectingConnector {
    func fetchServerCatalogScanStatus(changedSince: Date?) async throws -> ServerCatalogScanStatus {
        try await connect()
        let libraries = try await scannedLibraries()
        let snapshot = try await client.catalogChangeStatus(libraries: libraries)
        return ServerCatalogScanStatus(
            isScanning: false,
            itemCount: Int64(snapshot.itemCount),
            lastCompletedScanAt: nil,
            contentRevision: snapshot.contentRevision,
            changedItemCount: await readableAgainCount()
        )
    }

    /// 清单没变时,上次读不出来的书也该再试:隔一天只问那几本,有一本能读了才值得增量刷新一次。
    private func readableAgainCount() async -> Int? {
        let due = unreadBooks.dueForRetry()
        guard !due.isEmpty else { return nil }
        let readable = await client.readableItemIDs(among: due.map(\.id))
        plog("📚 abs asked again for \(due.count) unread item(s): readable=\(readable.count)")
        guard readable.isEmpty else { return readable.count }
        unreadBooks.noteRetry()
        return nil
    }
}

extension AudiobookshelfSource: CatalogDriftReportingConnector {
    func takeCatalogDriftObservation() -> Bool {
        defer { catalogDriftInLastWalk = false }
        return catalogDriftInLastWalk
    }
}

extension AudiobookshelfSource: ServerListeningProgressConnector {
    func fetchServerListeningProgress(for songPaths: [String]) async throws -> [ServerListeningProgress] {
        guard !songPaths.isEmpty else { return [] }
        if songPaths.count == 1 {
            return try await fetchServerBookListeningProgress(containing: songPaths[0]).filter { $0.songPath == songPaths[0] }
        }
        try await connect()
        let progress = try await client.mediaProgress()
        guard !progress.isEmpty else { return [] }
        let reported = Set(progress.lazy.map(\.libraryItemID))
        var wantedIDs = Set<String>()
        var wantedPaths = Set<String>()
        for path in songPaths {
            if let id = AudiobookshelfAPIProtocol.itemID(fromTrackPath: path), reported.contains(id) {
                wantedIDs.insert(id)
                wantedPaths.insert(path)
            }
        }
        let records = progress.filter { wantedIDs.contains($0.libraryItemID) }
        let result = try await progressReader.read(records, client: client, excluding: excludedLibraryIDs)
        return result.filter { wantedPaths.contains($0.songPath) }
    }

    /// 一个条目在服务端只有一条进度(整本书的时间轴),换算成各个文件:当前文件之前的算听完。
    /// 没有更新时间的那条不回:拿「现在」顶替会让它永远比本机新。
    func fetchServerBookListeningProgress(containing songPath: String) async throws -> [ServerListeningProgress] {
        guard let reference = AudiobookshelfAPIProtocol.trackReference(from: songPath) else { return [] }
        try await connect()
        let records = try await client.mediaProgress().filter { $0.libraryItemID == reference.itemID && $0.lastUpdate != nil }
        guard !records.isEmpty else { return [] }
        if let hit = await progressReader.cachedTracks(for: reference.itemID, records: records, excluding: excludedLibraryIDs) {
            return hit
        }
        guard let item = try await catalogItem(id: reference.itemID), !excludedLibraryIDs.contains(item.libraryID) else { return [] }
        let episodeIndex = item.episodeIndex(forProgressCount: records.count)
        var result: [ServerListeningProgress] = []
        for progress in records {
            guard let stamp = progress.lastUpdate else { continue }
            for track in item.trackProgress(from: progress, episodeIndex: episodeIndex) {
                result.append(ServerListeningProgress(
                    songPath: AudiobookshelfAPIProtocol.trackPath(
                        itemID: item.id,
                        kind: track.kind,
                        fileExtension: track.fileExtension
                    ),
                    position: track.position,
                    duration: track.duration,
                    isFinished: track.isFinished,
                    updatedAt: stamp
                ))
            }
        }
        return result
    }

    func reportListeningProgress(songPath: String, position: TimeInterval, duration: TimeInterval, isFinished: Bool) async throws {
        guard let reference = AudiobookshelfAPIProtocol.trackReference(from: songPath) else { return }
        try await connect()
        guard let item = try await catalogItem(id: reference.itemID),
              let payload = item.serverProgress(for: reference.kind, position: position, isFinished: isFinished) else {
            return
        }
        try await client.updateMediaProgress(
            itemID: item.id,
            episodeID: payload.episodeID,
            currentTime: payload.currentTime,
            duration: payload.duration,
            isFinished: payload.isFinished
        )
    }
}

extension AudiobookshelfSource: ServerChapterProvidingConnector {
    func fetchServerChapters(songPath: String) async throws -> SpokenWordServerChapters? {
        guard let reference = AudiobookshelfAPIProtocol.trackReference(from: songPath),
              let item = try await catalogItem(id: reference.itemID) else { return nil }
        return item.playbackChapters(for: reference.kind, sourceID: sourceID)
    }
}

// MARK: - 外部文字稿(#461)

extension AudiobookshelfSource: ServerTranscriptFileConnector {
    /// 和有声内容别的文字稿读取一样的上限(几十小时的书,文字稿常有十几 MB)。
    private static let transcriptByteLimit = LyricsSidecarTargetPolicy.maximumSpokenWordReadByteCount
    /// 条目里没登记文字稿时,隔这么久才再向服务端取一次条目看看。
    private static let transcriptRecheckInterval: TimeInterval = 10 * 60

    func fetchServerLyrics(for path: String) async -> String? {
        guard case .content(let text) = await readServerLyrics(for: path) else { return nil }
        return text
    }

    /// 音频旁边同名的文字稿(.vtt、.srt、.lrc、.ttml……),时间是这个文件自己的。
    /// 新放进文件夹的文件要服务端扫描后才登记:手上的条目里没有时,隔一阵再取一次条目看看。
    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        guard let reference = AudiobookshelfAPIProtocol.trackReference(from: path) else { return .absent }
        do {
            try await connect()
            let initial = try await transcriptItem(id: reference.itemID)
            guard var item = initial.item else { return .absent }
            // 刚向服务端取回来的条目不再取第二遍。
            var refreshed = initial.isFresh
            while true {
                switch try await client.transcriptDocument(
                    for: reference,
                    in: item,
                    maximumBytes: Self.transcriptByteLimit
                ) {
                case .document(let fileName, let text):
                    plog("📜 audiobookshelf transcript '\(fileName)' for item \(reference.itemID)")
                    return .content(text)
                case .stale where !refreshed:
                    break
                case .absent where !refreshed && shouldRecheckTranscripts(itemID: reference.itemID):
                    break
                case .stale, .absent:
                    return .absent
                }
                guard let fresh = try await fetchTranscriptItem(id: reference.itemID) else { return .absent }
                item = fresh
                refreshed = true
            }
        } catch {
            if !(error is CancellationError) {
                plog("⚠️ audiobookshelf transcript read failed: \(error.localizedDescription)")
            }
            return .unavailable
        }
    }

    func prepareServerTranscriptReload(for path: String) async -> ServerTranscriptRegistration {
        guard let reference = AudiobookshelfAPIProtocol.trackReference(from: path) else {
            return .missing(.failed)
        }
        do {
            try await connect()
            guard let item = try await fetchTranscriptItem(id: reference.itemID) else { return .missing(.failed) }
            if !item.transcriptFiles(for: reference.kind).isEmpty { return .registered }
            if item.isSingleFileItem { return .missing(.singleFileItem) }
            switch try await client.scanItem(id: reference.itemID) {
            case .scanned:
                guard let scanned = try await fetchTranscriptItem(id: reference.itemID) else { return .missing(.rescanned) }
                return scanned.transcriptFiles(for: reference.kind).isEmpty ? .missing(.rescanned) : .registered
            case .notPermitted:
                return .missing(.notPermitted)
            case .failed(let status):
                plog("⚠️ audiobookshelf scan of item \(reference.itemID) failed: HTTP \(status)")
                return .missing(.failed)
            }
        } catch {
            return .unavailable
        }
    }

    func serverAudioFileName(for path: String) async -> String? {
        guard let reference = AudiobookshelfAPIProtocol.trackReference(from: path),
              let item = try? await catalogItem(id: reference.itemID) else { return nil }
        return item.audioFile(for: reference.kind)?.fileName
    }

    /// 找文字稿用的条目:手上的带着文件清单就用它,精简形态的(看不出旁边有什么文件)再取一次。
    private func transcriptItem(id: String) async throws -> (item: AudiobookshelfCatalogItem?, isFresh: Bool) {
        if let cached = recentItems.item(for: id), cached.listsLibraryFiles { return (cached, false) }
        return (try await fetchTranscriptItem(id: id), true)
    }

    private func fetchTranscriptItem(id: String) async throws -> AudiobookshelfCatalogItem? {
        let item = try await client.item(id: id)
        transcriptItemFetchedAt[id] = Date()
        if let item { recentItems.insert(item) } else { recentItems.remove(id: id) }
        return item
    }

    private func shouldRecheckTranscripts(itemID: String) -> Bool {
        guard let fetchedAt = transcriptItemFetchedAt[itemID] else { return true }
        return Date().timeIntervalSince(fetchedAt) >= Self.transcriptRecheckInterval
    }
}

protocol AudiobookshelfProgressConnector: MusicSourceConnector {
    func fetchRecentListeningProgress() async throws -> [ServerListeningProgress]
}

extension AudiobookshelfSource: AudiobookshelfProgressConnector {
    func fetchRecentListeningProgress() async throws -> [ServerListeningProgress] {
        try await connect()
        let records = AudiobookshelfAPIProtocol.recentProgressRecords(from: try await client.mediaProgress())
        // 书籍级代表行直接接收整本书的时间轴进度，无需在后台刷新时批量拉取几十本书的单集展开清单。
        var bookEntries: [ServerListeningProgress] = []
        var podcastRecords: [AudiobookshelfMediaProgress] = []
        for record in records {
            guard let stamp = record.lastUpdate else { continue }
            if record.episodeID == nil {
                bookEntries.append(
                    ServerListeningProgress(
                        songPath: AudiobookshelfAPIProtocol.catalogEntryPath(itemID: record.libraryItemID, kind: .book),
                        position: record.currentTime,
                        duration: record.duration,
                        isFinished: record.isFinished,
                        updatedAt: stamp
                    )
                )
            } else {
                podcastRecords.append(record)
            }
        }
        if !podcastRecords.isEmpty,
           let expandedPodcasts = try? await progressReader.read(podcastRecords, client: client, excluding: excludedLibraryIDs) {
            bookEntries.append(contentsOf: expandedPodcasts)
        }
        return bookEntries
    }
}

extension AudiobookshelfSource: ServerPagedBookConnector {
    func fetchBookChapterPage(
        reference: ServerPagedBookReference,
        offset: Int,
        limit: Int
    ) async throws -> ServerBookChapterPage {
        try await connect()
        guard let item = try await catalogItem(id: reference.itemID),
              !excludedLibraryIDs.contains(item.libraryID) else {
            throw SourceError.fileNotFound(reference.itemID)
        }
        let progress = (try? await client.mediaProgress().filter { $0.libraryItemID == item.id }) ?? []
        return item.chapterPage(
            sourceID: sourceID,
            libraryID: item.libraryID,
            offset: offset,
            limit: limit,
            progressRecords: progress
        )
    }
}

extension RoutedAudiobookshelfConnector: AudiobookshelfProgressConnector {
    func fetchRecentListeningProgress() async throws -> [ServerListeningProgress] {
        try await routing.withRead { connector in
            guard let provider = connector as? any AudiobookshelfProgressConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await provider.fetchRecentListeningProgress()
        }
    }
}

extension SourceManager {
    func fetchRecentAudiobookshelfProgress(for source: MusicSource) async throws -> [ServerListeningProgress] {
        guard let provider = connector(for: source) as? any AudiobookshelfProgressConnector else {
            throw PagedSongCatalogError.unavailable
        }
        return try await provider.fetchRecentListeningProgress()
    }
}

extension AudiobookshelfSource: ServerSongPathProvidingConnector {
    func fetchServerFilePath(for path: String) async throws -> String? {
        guard let reference = AudiobookshelfAPIProtocol.trackReference(from: path) else { return nil }
        try await connect()
        guard let item = try await catalogItem(id: reference.itemID) else { return nil }
        return SongPathPresentationPolicy.providerPath(item.audioFile(for: reference.kind)?.serverFilePath)
    }
}
