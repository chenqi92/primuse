#if os(tvOS)
import CryptoKit
import Foundation
import PrimuseKit

/// Reuses the same server adapters as the phone and desktop so resource
/// references retain their authentication and server-specific meaning.
actor TVSourceAssetReader {
    static let shared = TVSourceAssetReader()
    private let registry: StreamResolverRegistry
    private let session: URLSession
    private let audiobookshelfTransport: AudiobookshelfRequestTransport?

    init(
        registry: StreamResolverRegistry = .shared,
        session: URLSession? = nil,
        audiobookshelfTransport: AudiobookshelfRequestTransport? = nil
    ) {
        self.audiobookshelfTransport = audiobookshelfTransport
        self.registry = registry
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 20
        self.session = session ?? URLSession(configuration: configuration, delegate: TVInsecureTLSDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// 连不上、登录被拒的文件类来源,见 `TVFileSourceRest`。
    private var fileSourceRest = TVFileSourceRest()

    private struct CachedConnector {
        let identity: String
        let connector: any MusicSourceConnector
    }
    private var connectors: [String: CachedConnector] = [:]

    /// 群晖 Audio Station 在电视上不经 App 连接器,直接用 Kit 的客户端;同样按源缓存,
    /// 接口发现、QuickConnect 解析与登录会话跨封面、歌词请求复用。
    private struct CachedAudioStationClient {
        let identity: String
        let client: SynologyAudioStationClient
    }
    private var audioStationClients: [String: CachedAudioStationClient] = [:]

    nonisolated static func supports(_ type: MusicSourceType) -> Bool {
        type.isSubsonicFamily
            || [.jellyfin, .emby, .plex, .songloft, .synologyAudioStation, .audiobookshelf, .tingReader].contains(type)
            || supportsFileArtwork(type)
    }

    nonisolated static func supportsFileArtwork(_ type: MusicSourceType) -> Bool {
        TVMetadataReaderPool.resolvedStreamTypes.contains(type)
            || [.smb, .nfs, .ftp, .sftp, .local].contains(type)
    }

    private final class CachedAudiobookshelfClient {
        let identity: String
        let client: AudiobookshelfServiceClient
        var items = AudiobookshelfRecentItems()
        let progressReader = AudiobookshelfProgressReader()
        var transcriptCheckedAt: [String: Date] = [:]

        init(identity: String, client: AudiobookshelfServiceClient) {
            self.identity = identity
            self.client = client
        }
    }
    private var audiobookshelfClients: [String: CachedAudiobookshelfClient] = [:]

    /// 把本机这首歌的位置报到 Audiobookshelf(整本书的时间轴由条目的文件布局换算)。
    func reportAudiobookshelfProgress(
        song: Song,
        source: MusicSource,
        credential: SourceCredential?,
        position: TimeInterval,
        isFinished: Bool
    ) async {
        guard source.type == .audiobookshelf,
              let reference = AudiobookshelfAPIProtocol.trackReference(from: song.filePath) else { return }
        do {
            // Only retry the read on an alternate endpoint. Never replay an ambiguous progress write.
            let (client, item) = try await readAudiobookshelf(source) { route in
                let cache = self.audiobookshelfCache(for: route, credential: credential)
                let item = try await self.audiobookshelfItem(for: reference, lastModified: song.lastModified, in: cache)
                return (cache.client, item)
            }
            guard let item, let payload = item.serverProgress(for: reference.kind, position: position, isFinished: isFinished) else { return }
            try await client.updateMediaProgress(
                itemID: item.id,
                episodeID: payload.episodeID,
                currentTime: payload.currentTime,
                duration: payload.duration,
                isFinished: payload.isFinished
            )
        } catch {
            plog("🎧 TV Audiobookshelf progress push failed '\(song.title)': \(error.localizedDescription)")
        }
    }

    /// 封面与进度上报共用一份登录会话;配置或凭据变了才重建。
    private func audiobookshelfCache(for source: MusicSource, credential: SourceCredential?) -> CachedAudiobookshelfClient {
        let identity = Self.cacheIdentity(source: source, credential: credential)
        if let cached = audiobookshelfClients[source.id], cached.identity == identity { return cached }
        if let staleClient = audiobookshelfClients.removeValue(forKey: source.id)?.client {
            Task { await staleClient.invalidateSession() }
        }
        let client = AudiobookshelfServiceClient(source: source, credential: credential, transport: audiobookshelfTransport)
        let cache = CachedAudiobookshelfClient(identity: identity, client: client)
        audiobookshelfClients[source.id] = cache
        return cache
    }

    private func audiobookshelfItem(
        for reference: AudiobookshelfAPIProtocol.TrackReference, lastModified: Date?, in cache: CachedAudiobookshelfClient
    ) async throws -> AudiobookshelfCatalogItem? {
        if let item = cache.items.item(for: reference.itemID),
           (lastModified ?? .distantPast).timeIntervalSinceReferenceDate
               <= (item.updatedAt ?? .distantPast).timeIntervalSinceReferenceDate,
           item.audioFile(for: reference.kind) != nil { return item }
        let item = try await cache.client.item(id: reference.itemID)
        if let item { cache.items.insert(item) } else { cache.items.remove(id: reference.itemID) }
        return item
    }

    func audiobookshelfListeningDetails(
        for song: Song, source: MusicSource, credential: SourceCredential?
    ) async -> (server: SpokenWordServerChapters, showNotes: String?) {
        guard source.type == .audiobookshelf,
              let reference = AudiobookshelfAPIProtocol.trackReference(from: song.filePath) else { return (.init(), nil) }
        guard let item = try? await readAudiobookshelf(source, operation: { route in
            let cache = self.audiobookshelfCache(for: route, credential: credential)
            return try await self.audiobookshelfItem(for: reference, lastModified: song.lastModified, in: cache)
        }) else { return (.init(), nil) }
        let notes: String?
        switch reference.kind {
        case .episode(let id): notes = item.episodes.first { $0.id == id }?.showNotes
        case .file: notes = nil
        }
        return (item.playbackChapters(for: reference.kind, sourceID: song.sourceID, songID: TVScanPipelinePolicy.canonicalSongID), notes)
    }

    private struct CachedTingReaderClient {
        let identity: String
        let client: TingReaderServiceClient
    }
    private var tingReaderClients: [String: CachedTingReaderClient] = [:]

    func recentTingReaderProgress(source: MusicSource, credential: SourceCredential?) async throws -> [TingReaderListeningProgress] {
        try await tingReaderClient(for: source, credential: credential).recentProgress()
    }

    func recentAudiobookshelfProgress(source: MusicSource, credential: SourceCredential?) async throws -> [ServerListeningProgress] {
        guard source.type == .audiobookshelf else { return [] }
        return try await readAudiobookshelf(source) { route in
            let cache = self.audiobookshelfCache(for: route, credential: credential)
            let records = AudiobookshelfAPIProtocol.recentProgressRecords(from: try await cache.client.mediaProgress())
            var output: [ServerListeningProgress] = []
            for record in records where record.episodeID == nil {
                guard let stamp = record.lastUpdate else { continue }
                output.append(
                    ServerListeningProgress(
                        songPath: AudiobookshelfAPIProtocol.catalogEntryPath(itemID: record.libraryItemID, kind: .book),
                        position: record.currentTime,
                        duration: record.duration,
                        isFinished: record.isFinished,
                        updatedAt: stamp
                    )
                )
            }
            if let expanded = try? await cache.progressReader.read(
                records,
                client: cache.client,
                excluding: Set(source.excludedServerLibraryIDs)
            ) {
                output.append(contentsOf: expanded)
            }
            return output
        }
    }

    private func audiobookProgress(
        _ reference: AudiobookshelfAPIProtocol.TrackReference, modified: Date?,
        source: MusicSource, credential: SourceCredential?
    ) async throws -> (AudiobookshelfCatalogItem?, [AudiobookshelfMediaProgress]) {
        try await readAudiobookshelf(source) { route in
            let cache = self.audiobookshelfCache(for: route, credential: credential)
            let records = try await cache.client.mediaProgress().filter { $0.libraryItemID == reference.itemID }
            guard !records.isEmpty else { return (nil, []) }
            let item = try await self.audiobookshelfItem(for: reference, lastModified: modified, in: cache)
            return (item, records)
        }
    }

    private func readAudiobookshelf<T: Sendable>(
        _ source: MusicSource, operation: (MusicSource) async throws -> T
    ) async throws -> T {
        guard source.usesConnectionRoutes else { return try await operation(source) }
        let runtime = SourceConnectionRuntime.shared
        let routes = await runtime.connectionAttemptCandidates(for: source)
        var lastError: Error = TVScanError.connectFailed
        for route in routes {
            try Task.checkCancellation()
            guard let candidate = await source.reachableConnectionSource(for: route) else { continue }
            do {
                let result = try await operation(candidate)
                await runtime.record(route.kind, for: source.id)
                return result
            } catch {
                lastError = error
                let local = await runtime.activeKind(for: source.id) == .localAddress
                if TVSourceConnectionFailoverPolicy.abandonsStalledPrivateRoute(
                    after: error, kind: route.kind, hasAlternative: routes.count > 1, routeEstablished: local
                ) {
                    await runtime.recordLocalHandshakeFailure(for: source.id)
                    continue
                }
                guard await TVSourceConnectionFailoverPolicy.confirmsUnreachableEndpoint(after: error, endpoint: route.endpoint)
                else { throw error }
            }
        }
        throw lastError
    }

    /// 把本机这一章的位置报到 Ting Reader。服务端按章记,不用换算时间轴。
    func reportTingReaderProgress(
        song: Song,
        source: MusicSource,
        credential: SourceCredential?,
        position: TimeInterval,
        isFinished: Bool
    ) async {
        guard source.type == .tingReader,
              let reference = TingReaderAPIProtocol.trackReference(from: song.filePath) else { return }
        do {
            try await tingReaderClient(for: source, credential: credential).updateProgress(
                bookID: reference.bookID,
                chapterID: reference.chapterID,
                position: TingReaderProgressPolicy.reportedPosition(
                    position: position,
                    duration: song.duration,
                    isFinished: isFinished
                ),
                duration: song.duration
            )
        } catch {
            plog("🎧 TV Ting Reader progress push failed '\(song.title)': \(error.localizedDescription)")
        }
    }

    /// 服务端记的这一条的进度(别的客户端听到的位置),换条目时拿来续播;源不记进度、取不到时为 nil。
    func serverSpokenWordProgress(
        song: Song,
        source: MusicSource,
        credential: SourceCredential?
    ) async -> TVServerSpokenWordProgress? {
        do {
            switch source.type {
            case .tingReader:
                guard let reference = TingReaderAPIProtocol.trackReference(from: song.filePath) else { return nil }
                let chapters = try await tingReaderClient(for: source, credential: credential)
                    .chapters(bookID: reference.bookID)
                guard let chapter = chapters.first(where: { $0.id == reference.chapterID }),
                      let progress = TingReaderProgressPolicy.progress(for: chapter) else { return nil }
                return TVServerSpokenWordProgress(
                    position: progress.position,
                    duration: progress.duration,
                    isFinished: progress.isFinished,
                    updatedAt: progress.updatedAt
                )
            case .audiobookshelf:
                guard let reference = AudiobookshelfAPIProtocol.trackReference(from: song.filePath) else { return nil }
                let (item, records) = try await audiobookProgress(
                    reference, modified: song.lastModified, source: source, credential: credential
                )
                guard !records.isEmpty else { return nil }
                guard let item else { return nil }
                let episodeIndex = item.episodeIndex(forProgressCount: records.count)
                // 书是整本一条进度,播客每集一条;换算到这个文件 / 这一集。
                for record in records {
                    guard let stamp = record.lastUpdate,
                          let track = item.trackProgress(from: record, episodeIndex: episodeIndex).first(where: { $0.kind == reference.kind }) else {
                        continue
                    }
                    return TVServerSpokenWordProgress(
                        position: track.position,
                        duration: track.duration,
                        isFinished: track.isFinished,
                        updatedAt: stamp
                    )
                }
                return nil
            default:
                return nil
            }
        } catch {
            plog("🎧 TV server progress read failed '\(song.title)': \(error.localizedDescription)")
            return nil
        }
    }

    /// 这一条所在那本书在服务端的各条进度,按歌曲路径;续播时看别的设备是不是已经听到了这本书的另一条。
    /// 取不到时为 nil。Audiobookshelf 没有更新时间的那条不回:拿「现在」顶替会让它永远比本机新。
    func serverSpokenWordBookProgress(
        song: Song,
        source: MusicSource,
        credential: SourceCredential?
    ) async -> [String: TVServerSpokenWordProgress]? {
        do {
            switch source.type {
            case .tingReader:
                guard let reference = TingReaderAPIProtocol.trackReference(from: song.filePath) else { return nil }
                let chapters = try await tingReaderClient(for: source, credential: credential)
                    .chapters(bookID: reference.bookID)
                var result: [String: TVServerSpokenWordProgress] = [:]
                for chapter in chapters {
                    guard let progress = TingReaderProgressPolicy.progress(for: chapter) else { continue }
                    let path = TingReaderAPIProtocol.trackPath(
                        bookID: reference.bookID,
                        chapterID: chapter.id,
                        fileExtension: chapter.fileExtension
                    )
                    result[path] = TVServerSpokenWordProgress(
                        position: progress.position,
                        duration: progress.duration,
                        isFinished: progress.isFinished,
                        updatedAt: progress.updatedAt
                    )
                }
                return result
            case .audiobookshelf:
                guard let reference = AudiobookshelfAPIProtocol.trackReference(from: song.filePath) else { return nil }
                let (item, records) = try await audiobookProgress(
                    reference, modified: song.lastModified, source: source, credential: credential
                )
                guard !records.isEmpty else { return [:] }
                guard let item else { return nil }
                let episodeIndex = item.episodeIndex(forProgressCount: records.count)
                var result: [String: TVServerSpokenWordProgress] = [:]
                for record in records {
                    guard let stamp = record.lastUpdate else { continue }
                    for track in item.trackProgress(from: record, episodeIndex: episodeIndex) {
                        let path = AudiobookshelfAPIProtocol.trackPath(
                            itemID: item.id,
                            kind: track.kind,
                            fileExtension: track.fileExtension
                        )
                        result[path] = TVServerSpokenWordProgress(
                            position: track.position,
                            duration: track.duration,
                            isFinished: track.isFinished,
                            updatedAt: stamp
                        )
                    }
                }
                return result
            default:
                return nil
            }
        } catch {
            plog("🎧 TV server book progress read failed '\(song.title)': \(error.localizedDescription)")
            return nil
        }
    }

    /// Ting Reader 网页端给这本书设的片头 / 片尾。按书缓存十分钟;取到的同时记进本机,下一章开播时同步可用。
    func tingReaderIntroOutro(song: Song, source: MusicSource, credential: SourceCredential?) async -> SpokenWordIntroOutro? {
        guard source.type == .tingReader,
              let reference = TingReaderAPIProtocol.trackReference(from: song.filePath) else { return nil }
        let key = "\(source.id)|\(reference.bookID)"
        if let snapshot = tingReaderSkipSnapshots[key],
           Date().timeIntervalSince(snapshot.fetchedAt) < Self.tingReaderSkipLifetime {
            return snapshot.skip
        }
        do {
            guard let book = try await tingReaderClient(for: source, credential: credential)
                .book(id: reference.bookID) else { return nil }
            tingReaderSkipSnapshots[key] = (Date(), book.skip)
            SpokenWordServerIntroOutroCache.update(book.skip, sourceID: source.id, bookID: reference.bookID)
            return book.skip
        } catch {
            plog("🎧 TV Ting Reader intro/outro read failed '\(song.title)': \(error.localizedDescription)")
            return nil
        }
    }

    private var tingReaderSkipSnapshots: [String: (fetchedAt: Date, skip: SpokenWordIntroOutro)] = [:]
    private static let tingReaderSkipLifetime: TimeInterval = 600

    /// 封面与进度上报共用一份登录会话;配置或凭据变了才重建。
    private func tingReaderClient(for source: MusicSource, credential: SourceCredential?) -> TingReaderServiceClient {
        let identity = Self.cacheIdentity(source: source, credential: credential)
        if let cached = tingReaderClients[source.id], cached.identity == identity { return cached.client }
        if let stale = tingReaderClients.removeValue(forKey: source.id) {
            Task { await stale.client.invalidateSession() }
        }
        let client = TingReaderServiceClient(source: source, credential: credential)
        tingReaderClients[source.id] = CachedTingReaderClient(identity: identity, client: client)
        return client
    }

    /// 依次要试的线路;nil 表示不分线路,用源本身。隧道的端口到真要用那条线路时才去拿。
    private func routeCandidates(for source: MusicSource) async -> [SourceConnectionCandidate?] {
        guard source.usesConnectionRoutes else { return [nil] }
        return await SourceConnectionRuntime.shared.connectionAttemptCandidates(for: source)
    }

    func artworkData(reference: String, source: MusicSource, credential: SourceCredential?, maximumBytes: Int, maximumPixels: Int = 480) async -> Data? {
        // 封面库自己起的文件名不去问:源里没有这个文件。
        guard SourceArtworkPolicy.canAskSource(for: reference) else { return nil }
        if Self.supportsFileArtwork(source.type) {
            return await fileArtworkData(reference: reference, source: source, credential: credential, maximumBytes: maximumBytes)
        }
        let routes = await routeCandidates(for: source)
        // A route that dropped the connection mid-transfer says nothing about
        // the cover; the loader asks again soon instead of in five minutes.
        var interrupted = false
        defer {
            if interrupted {
                SourceArtworkFailureRetention.shared.recordInterruptedTransfer(sourceID: source.id, reference: reference)
            } else if !Task.isCancelled {
                SourceArtworkFailureRetention.shared.recordSettledLoad(sourceID: source.id, reference: reference)
            }
        }
        for route in routes {
            guard let routed = await source.reachableConnectionSource(for: route) else { continue }
            guard !Task.isCancelled else { return nil }
            do {
                let data: Data?
                if routed.type == .synologyAudioStation {
                    // 只认扫描时写进 `coverArtFileName` 的引用;没有封面时是 nil,交给刮削。
                    guard SynologyAudioStationCoverReference(rawValue: reference) != nil else { return nil }
                    data = try await audioStationClient(for: routed, credential: credential)
                        .artwork(reference: reference, maxBytes: maximumBytes)
                } else if routed.type == .audiobookshelf {
                    guard AudiobookshelfAPIProtocol.coverItemID(fromReference: reference) != nil else { return nil }
                    data = try await audiobookshelfCache(for: routed, credential: credential).client
                        .coverData(reference: reference, maximumBytes: maximumBytes)
                } else if routed.type == .tingReader {
                    guard TingReaderAPIProtocol.coverReference(from: reference) != nil else { return nil }
                    data = try await tingReaderClient(for: routed, credential: credential)
                        .coverData(reference: reference, maximumBytes: maximumBytes)
                } else {
                    guard let connector = connector(for: routed, credential: credential) else { return nil }
                    data = try await connector.fetchArtworkData(for: reference, maximumBytes: maximumBytes, purpose: maximumPixels > 480 ? .fullResolution : .thumbnail)
                }
                try Task.checkCancellation()
                interrupted = false
                if data == nil {
                    pdiag("🖼️ tv artwork fetch empty source=\(routed.type.rawValue) ref=\(reference)")
                }
                return data
            } catch is CancellationError { return nil }
            catch {
                if PlainHTTPClient.isInterruptedExchange(error) { interrupted = true }
                pdiag("🖼️ tv artwork fetch failed source=\(routed.type.rawValue) ref=\(reference) error=\(error.localizedDescription)")
                continue
            }
        }
        return nil
    }

    private func fileArtworkData(
        reference: String,
        source: MusicSource,
        credential: SourceCredential?,
        maximumBytes: Int
    ) async -> Data? {
        guard maximumBytes > 0,
              !reference.isEmpty,
              !reference.contains("://"),
              !reference.hasPrefix("//"),
              !MetadataAssetStore.isLocalCoverFileName(reference) else { return nil }
        if !source.type.usesOpaqueDirectoryIdentifiers, source.type != .s3 {
            // NFS 的路径是「nfs::<共享>::<文件>」,不以「/」开头。
            guard reference.hasPrefix("/") || (source.type == .nfs && reference.hasPrefix("nfs::")) else { return nil }
        }
        // 所有来源的封面共用两个后台名额:一台关着的 NAS 每张都等到超时,别的源的封面就全排在后面。
        guard !fileSourceRest.isResting(source.id, credential: credential) else { return nil }
        let startedAt = ContinuousClock.now
        var interrupted = false
        defer {
            if interrupted {
                SourceArtworkFailureRetention.shared.recordInterruptedTransfer(sourceID: source.id, reference: reference)
            } else if !Task.isCancelled {
                SourceArtworkFailureRetention.shared.recordSettledLoad(sourceID: source.id, reference: reference)
            }
        }
        if let reader = TVPlaybackCoordinator.makeDirectReader(
            source: source, filePath: reference, credential: credential
        ) {
            do {
                let count = try await reader.contentLength()
                guard count > 0, count <= Int64(maximumBytes) else {
                    await reader.close()
                    return nil
                }
                let data = try await reader.read(offset: 0, length: count)
                await reader.close()
                fileSourceRest.succeeded(source.id)
                return data
            } catch is CancellationError {
                await reader.close()
                return nil
            } catch {
                if PlainHTTPClient.isInterruptedExchange(error) { interrupted = true }
                fileSourceRest.failed(source.id, credential: credential, error: error, elapsed: startedAt.duration(to: .now))
                await reader.close()
                pdiag("🖼️ tv artwork fetch failed source=\(source.type.rawValue) ref=\(reference) error=\(error.localizedDescription)")
                return nil
            }
        }
        guard TVMetadataReaderPool.resolvedStreamTypes.contains(source.type) else { return nil }
        let artwork = Song(
            id: "artwork:\(source.id):\(reference)",
            title: (reference as NSString).lastPathComponent,
            fileFormat: .mp3,
            filePath: reference,
            sourceID: source.id
        )
        do {
            for attempt in 0...1 {
                let resolved = try await BaiduPanStreamResolver.$diagnosticLogger.withValue({ plog($0) }) {
                    try await registry.resolve(for: artwork, source: source, credential: credential)
                }
                var request = URLRequest(url: resolved.url)
                for (name, value) in resolved.headers { request.setValue(value, forHTTPHeaderField: name) }
                let (data, response) = try await StreamResolverHTTPTransport.data(
                    for: request, session: session, maximumBytes: maximumBytes
                )
                if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    fileSourceRest.succeeded(source.id)
                    return data
                }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if CloudDriveStreamURLCache.isStaleDownloadURLStatusCode(status) {
                    await registry.invalidateCachedStreamURL(sourceID: source.id, fileID: reference)
                    if attempt == 0 { continue }
                }
                pdiag("🖼️ tv artwork fetch failed source=\(source.type.rawValue) ref=\(reference) http=\(status)")
                if status > 0 {
                    fileSourceRest.failed(source.id, credential: credential, error: HTTPResponseFailure(statusCode: status),
                                          elapsed: startedAt.duration(to: .now))
                }
                return nil
            }
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            if PlainHTTPClient.isInterruptedExchange(error) { interrupted = true }
            fileSourceRest.failed(source.id, credential: credential, error: error, elapsed: startedAt.duration(to: .now))
            pdiag("🖼️ tv artwork fetch failed source=\(source.type.rawValue) ref=\(reference) error=\(error.localizedDescription)")
            return nil
        }
    }

    /// 存进封面库的那一份:文件夹里的原图常有好几 MB,电视上只留缩好的,免得几千张把缓存占满。动图照原样存。
    nonisolated static func storableCover(_ data: Data, source: MusicSource?) async -> Data {
        guard let source, supportsFileArtwork(source.type), data.count > 600_000,
              !LibraryArtworkImageProcessor.isValidStoredArtwork(data, validateAnimation: true) else { return data }
        return await Task.detached(priority: .utility) { LibraryArtworkImageProcessor.process(data) }.value ?? data
    }

    func lyrics(path: String, source: MusicSource, credential: SourceCredential?) async -> ServerLyricsReadResult {
        let routes = await routeCandidates(for: source)
        for route in routes {
            guard let routed = await source.reachableConnectionSource(for: route) else { continue }
            guard !Task.isCancelled else { return .unavailable }
            let result: ServerLyricsReadResult
            if routed.type == .daoliyu {
                do {
                    let text = try await DaoLiYuServiceClient(source: routed, credential: credential)
                        .preferredLyrics(trackPath: path)
                    result = text.flatMap { $0.isEmpty ? nil : $0 }.map(ServerLyricsReadResult.content) ?? .absent
                } catch { continue }
            } else if routed.type == .audiobookshelf {
                guard let reference = AudiobookshelfAPIProtocol.trackReference(from: path) else { return .absent }
                do {
                    result = try await audiobookshelfTranscript(reference: reference, source: routed, credential: credential)
                } catch { continue }
            } else if routed.type == .synologyAudioStation {
                guard let id = SynologyAudioStationAPI.songID(fromTrackPath: path) else { return .unavailable }
                do {
                    let text = try await audioStationClient(for: routed, credential: credential).lyrics(id: id)
                    result = text.map(ServerLyricsReadResult.content) ?? .absent
                } catch let error as SynologyAudioStationError {
                    // 套件没有歌词接口时服务端永远给不出歌词,如实说「没有」(与 iPhone 端一致)。
                    switch error {
                    case .apiNotFound, .unsupportedVersion: result = .absent
                    default: continue
                    }
                } catch { continue }
            } else {
                guard let connector = connector(for: routed, credential: credential) as? any ServerLyricsConnector else { return .unavailable }
                result = await connector.readServerLyrics(for: path)
            }
            guard !Task.isCancelled else { return .unavailable }
            if case .unavailable = result { continue }
            return result
        }
        return .unavailable
    }

    /// Audiobookshelf 音频旁边同名的外部文字稿(#461),和 iPhone 同一套挑法、同一套时间换算
    /// (`AudiobookshelfServiceClient.transcriptDocument`)。手上的条目里没有时,隔一阵再取一次条目看看。
    private func audiobookshelfTranscript(
        reference: AudiobookshelfAPIProtocol.TrackReference,
        source: MusicSource,
        credential: SourceCredential?
    ) async throws -> ServerLyricsReadResult {
        let cache = audiobookshelfCache(for: source, credential: credential)
        var refreshed = false
        var item = cache.items.item(for: reference.itemID)
        if item?.listsLibraryFiles != true {
            item = try await fetchAudiobookshelfTranscriptItem(reference.itemID, in: cache)
            refreshed = true
        }
        while let current = item {
            switch try await cache.client.transcriptDocument(
                for: reference,
                in: current,
                maximumBytes: LyricsSidecarTargetPolicy.maximumSpokenWordReadByteCount
            ) {
            case .document(_, let text):
                return .content(text)
            case .stale where !refreshed:
                break
            case .absent where !refreshed && cache.transcriptCheckedAt[reference.itemID].map({
                Date().timeIntervalSince($0) >= 10 * 60
            }) ?? true:
                break
            case .stale, .absent:
                return .absent
            }
            item = try await fetchAudiobookshelfTranscriptItem(reference.itemID, in: cache)
            refreshed = true
        }
        return .absent
    }

    private func fetchAudiobookshelfTranscriptItem(
        _ id: String,
        in cache: CachedAudiobookshelfClient
    ) async throws -> AudiobookshelfCatalogItem? {
        let item = try await cache.client.item(id: id)
        cache.transcriptCheckedAt[id] = Date()
        if let item { cache.items.insert(item) } else { cache.items.remove(id: id) }
        return item
    }

    /// Subsonic 一族的接口不给编码:按 `ContainerCodecProbe` 要的那几段经原文件流(`format=raw`)
    /// 读 M4A 这类容器的文件头,认出里面装的是 ALAC 还是 AAC。返回该记进 `Song.audioCodec` 的值
    /// (认不出时是容器本身,表示读过);连不上或服务端不认 Range 时为 nil,下次再读。
    func inspectedContainerCodec(
        for song: Song,
        source: MusicSource,
        credential: SourceCredential?
    ) async -> AudioFormat? {
        guard source.type.readsContainerCodecFromFileHeader,
              !song.isStreamDescriptor,
              song.fileFormat.holdsVariousCodecs else { return nil }
        let routes = await routeCandidates(for: source)
        for route in routes {
            guard let routed = await source.reachableConnectionSource(for: route) else { continue }
            guard !Task.isCancelled,
                  let connector = connector(for: routed, credential: credential) else { return nil }
            do {
                var probe = ContainerCodecProbe(container: song.fileFormat, fileSize: song.fileSize)
                while case .read(let offset, let length) = probe.step {
                    guard length > 0 else {
                        probe.consume(Data())
                        continue
                    }
                    let data = try await connector.fetchRange(path: song.filePath, offset: offset, length: length)
                    try Task.checkCancellation()
                    probe.consume(data)
                }
                guard case .finished(let codec) = probe.step else { return nil }
                return ContainerAudioCodecPolicy.inspectedCodec(codec, container: song.fileFormat)
            } catch is CancellationError {
                return nil
            } catch {
                plog("🎵 TV container codec read failed '\(song.title)': \(error.localizedDescription)")
                continue
            }
        }
        return nil
    }

    nonisolated static func cacheIdentity(source: MusicSource, credential: SourceCredential?) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let material = (try? encoder.encode(source)) ?? Data()
        let secret = (try? encoder.encode([credential?.username, credential?.password, credential?.token])) ?? Data()
        return SHA256.hash(data: material + secret).map { String(format: "%02x", $0) }.joined()
    }

    private func connector(for source: MusicSource, credential: SourceCredential?) -> (any MusicSourceConnector)? {
        let identity = Self.cacheIdentity(source: source, credential: credential)
        if let cached = connectors[source.id], cached.identity == identity { return cached.connector }
        let value: any MusicSourceConnector
        if source.type.isSubsonicFamily {
            value = SubsonicSource(sourceID: source.id, sourceType: source.type,
                host: source.host ?? "", port: source.port, useSsl: source.useSsl,
                basePath: source.basePath, username: credential?.username ?? source.username ?? "",
                password: credential?.password ?? credential?.token ?? "", authType: source.authType,
                alternateTLSValidationHostname: source.alternateTLSValidationHostname)
        } else if source.type == .songloft {
            value = SongloftSource(sourceID: source.id, host: source.host ?? "",
                port: source.port, useSSL: source.useSsl, basePath: source.basePath,
                username: credential?.username ?? source.username ?? "", password: credential?.password ?? "",
                alternateTLSValidationHostname: source.alternateTLSValidationHostname)
        } else {
            let kind: MediaServerSource.Kind
            switch source.type {
            case .jellyfin: kind = .jellyfin
            case .emby: kind = .emby
            case .plex: kind = .plex
            default: return nil
            }
            value = MediaServerSource(sourceID: source.id, kind: kind,
                host: source.host ?? "", port: source.port, useSsl: source.useSsl,
                basePath: source.basePath, username: credential?.username ?? source.username ?? "",
                secret: credential?.password ?? credential?.token ?? "", authType: source.authType,
                alternateTLSValidationHostname: source.alternateTLSValidationHostname)
        }
        connectors[source.id] = CachedConnector(identity: identity, connector: value)
        return value
    }

    private func audioStationClient(for source: MusicSource, credential: SourceCredential?) -> SynologyAudioStationClient {
        let identity = Self.cacheIdentity(source: source, credential: credential)
        if let cached = audioStationClients[source.id], cached.identity == identity { return cached.client }
        if let stale = audioStationClients.removeValue(forKey: source.id) {
            Task { await stale.client.invalidateSession() }
        }
        let client = SynologyAudioStationClient(
            source: source, credential: credential,
            deviceName: source.deviceId?.isEmpty == false ? SynologyAudioStationStreamResolver.trustedDeviceName : nil
        )
        audioStationClients[source.id] = CachedAudioStationClient(identity: identity, client: client)
        return client
    }

    /// Invalidates cached connectors, protocol clients, and intro/outro snapshots for deleted,
    /// disabled, or reconfigured sources so sessions and memory do not linger after removal.
    func invalidate(sourceIDs: Set<String>) async {
        guard !sourceIDs.isEmpty else { return }
        for id in sourceIDs {
            if let stale = connectors.removeValue(forKey: id) {
                await stale.connector.disconnect()
            }
            if let stale = audioStationClients.removeValue(forKey: id) {
                await stale.client.invalidateSession()
            }
            if let stale = audiobookshelfClients.removeValue(forKey: id) {
                await stale.client.invalidateSession()
            }
            if let stale = tingReaderClients.removeValue(forKey: id) {
                await stale.client.invalidateSession()
            }
        }
        tingReaderSkipSnapshots = tingReaderSkipSnapshots.filter { key, _ in
            !sourceIDs.contains { id in key == id || key.hasPrefix(id + ":") || key.hasPrefix(id + "|") }
        }
    }
}

@MainActor
extension TVStore {
    func refreshArtworkForFocusedSong(_ song: Song) async {
        let source = self.source(id: song.sourceID)
        guard source?.isEnabled != false, source?.isDeleted != true else { return }
        let bundle = credentialBundle
        let credentialProvider: (@Sendable () async -> SourceCredential?)? = source.map { source in
            { @Sendable in TVCredentialStore.credential(for: source, bundle: bundle) }
        }
        await TVArtworkLoader.shared.refreshFocusedCover(songID: song.id, reference: song.coverArtFileName,
            source: source, fnMusicClient: source.flatMap { fnMusicClient(for: $0.id) },
            credentialProvider: credentialProvider)
        if let source, !Task.isCancelled { await recoverMissingCover(for: song, source: source) }
    }

    /// `sourceID` 给不在曲库里的封面用(歌单自带的服务端封面,`songID` 是 `playlist:<id>`):
    /// 查不到歌曲时按它找音乐源,否则服务端封面引用没有凭据可用,只能落空。
    func songArtworkData(
        songID: String,
        coverRef: String?,
        animationCacheKey: String? = nil,
        sourceID fallbackSourceID: String? = nil,
        maximumPixels: Int = 1536
    ) async -> Data? {
        let source = (library.song(id: songID)?.sourceID ?? fallbackSourceID).flatMap { self.source(id: $0) }
        guard source?.isEnabled != false, source?.isDeleted != true else { return nil }
        // 凭据要查好几次钥匙串(同步跨进程调用,云盘源还要读 OAuth 令牌),而只有服务端封面
        // 接口、缓存又没命中时才用得上:交给加载器到那一步再在后台读,不在主线程上每张封面读一遍。
        let bundle = credentialBundle
        let credentialProvider: (@Sendable () async -> SourceCredential?)?
        if let source {
            credentialProvider = { @Sendable in TVCredentialStore.credential(for: source, bundle: bundle) }
        } else {
            credentialProvider = nil
        }
        let data = await TVArtworkLoader.shared.songCover(
            songID: songID, coverRef: coverRef,
            fnMusicSourceID: source?.id, fnMusicClient: source.flatMap { fnMusicClient(for: $0.id) },
            animationCacheKey: animationCacheKey, source: source, credentialProvider: credentialProvider, maximumPixels: maximumPixels
        )
        guard !Task.isCancelled, source.map({ self.source(id: $0.id) == $0 }) ?? true else { return nil }
        if data == nil, FileLogger.isDiagnosticModeActive {
            plog(
                "🖼️ tv cover miss song=\(songID.prefix(12))「\(library.song(id: songID)?.title ?? "?")」 "
                    + "source=\(source?.type.rawValue ?? "-") ref=\(coverRef ?? "nil")"
            )
        }
        return data
    }
}

/// 文件类来源连不上、登录被拒以后先歇一会儿,这段时间里它的封面不去问:免得一张张等到超时,也免得错的密码
/// 试上几十遍被 NAS 封掉。头一次歇一分钟,接着还不行歇五分钟;换了凭据、读成一张就清掉。
struct TVFileSourceRest {
    private struct Record {
        var credential: SourceCredential?
        var until: ContinuousClock.Instant
    }
    private var records: [String: Record] = [:]

    func isResting(_ sourceID: String, credential: SourceCredential?, now: ContinuousClock.Instant = .now) -> Bool {
        guard let record = records[sourceID], record.credential == credential else { return false }
        return record.until > now
    }

    mutating func succeeded(_ sourceID: String) { records[sourceID] = nil }

    mutating func failed(
        _ sourceID: String, credential: SourceCredential?, error: Error, elapsed: Duration, now: ContinuousClock.Instant = .now
    ) {
        guard Self.concernsWholeSource(error, elapsed: elapsed) else { return }
        let isRepeated = records[sourceID].map { $0.credential == credential } ?? false
        records[sourceID] = Record(credential: credential, until: now.advanced(by: .seconds(isRepeated ? 300 : 60)))
    }

    /// 只有这一个文件读不了(没有、没权限)的不算;等了八秒以上才失败的当作连不上。
    static func concernsWholeSource(_ error: Error, elapsed: Duration) -> Bool {
        if elapsed >= .seconds(8) { return true }
        if let failure = error as? HTTPResponseFailure { return failure.statusCode == 401 }
        if let failure = error as? StreamResolveError { return failure == .authFailed }
        if case SourceError.authenticationFailed = error { return true }
        guard let failure = error as? URLError else { return false }
        return [.timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet,
                .networkConnectionLost, .userAuthenticationRequired].contains(failure.code)
    }
}

enum TVAlbumCoverFallbackPolicy {
    /// 这个引用指的是服务器自己给的封面(飞牛、Navidrome、网址等)。这种封面暂时读不出来时留占位再试,
    /// 不拿在线按名字搜到的顶上:搜到的常是另一个版本,顶上以后还不会换回来。
    static func isServerCover(_ reference: String?) -> Bool {
        guard let reference, !reference.isEmpty else { return false }
        return SourceArtworkPolicy.isOpaqueCoverReference(reference) || FnMusicAPIProtocol.coverID(from: reference) != nil
            || SubsonicArtworkPolicy.coverArtID(reference: reference) != nil || reference.contains("://")
    }

    static func prefersCachedAlbumCoverBeforeSongSource(
        presentationRole: ArtworkPresentationRole,
        coverKey: String,
        sourceID: String?,
        coverRef: String?
    ) -> Bool {
        presentationRole != .animatedHero
            && !coverKey.isEmpty
            && !SourceArtworkPolicy.hasReference(sourceID: sourceID, reference: coverRef)
            && !StoredArtworkOrigin.preservesLocalChoice(coverRef)
    }

    static func resolveAfterSongCoverMiss(
        coverKey: String,
        artist: String,
        album: String,
        coverRef: String? = nil,
        animationCacheKey: String? = nil,
        assets: MetadataAssetStore = .shared,
        loader: TVArtworkLoader = .shared
    ) async -> Data? {
        guard !coverKey.isEmpty, !isServerCover(coverRef), !Task.isCancelled else { return nil }
        if let cached = await assets.cachedAlbumCover(forAlbumID: coverKey),
           let data = await loader.preparedAlbumArtwork(cached, albumID: coverKey, animationCacheKey: animationCacheKey) {
            return data
        }
        guard !Task.isCancelled else { return nil }
        return await loader.cover(key: coverKey, artist: artist, album: album)
    }
}

#endif

/// 服务端记的一条有声内容的进度,已经换算到这一条自己(书里的一个文件 / 一章 / 播客的一集)上。
struct TVServerSpokenWordProgress: Sendable, Equatable {
    let position: TimeInterval
    let duration: TimeInterval
    let isFinished: Bool
    let updatedAt: Date
}
