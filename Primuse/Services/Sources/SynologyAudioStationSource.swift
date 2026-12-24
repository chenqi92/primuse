import Foundation
import PrimuseKit

/// 群晖 Audio Station 音乐源:整库曲目、歌单与电台(只读镜像)、评分、歌词、封面与播放。
///
/// 与群晖直连(`SynologySource`,经 File Station 浏览文件夹)是两种源 —— 这里连的
/// 是 DSM 上的音乐套件本身。协议、会话续期与翻页都在 PrimuseKit 的
/// `SynologyAudioStationClient` 里,这里只负责接进连接器体系:证书信任走
/// `SmartSSLDelegate`、公网明文走 `TrustedHTTPTransport`,与其他 HTTP 源一致。
///
/// 播放:原文件用 `method=stream` 的 Range 读进稀疏缓存。服务端若不认 Range
/// (回 200),改成整曲下载一次再切片,之后同一个连接器都走本地文件。整轨切出来的
/// 虚拟音轨(`music_v_`)没有独立文件,只能拿服务端现转的 mp3。
actor SynologyAudioStationSource: RefreshingMetadataSongConnector, ServerLyricsConnector,
    ServerPlaylistConnector, ServerPlaylistCreatingConnector, ServerRatingConnector, ServerRadioConnector,
    MediaServerWritebackConnector {
    /// 诊断里「连接」这一步的上限。QuickConnect 要先解析中转,比直连地址慢。
    static let connectionTimeout: TimeInterval = 30

    let sourceID: String
    private let client: SynologyAudioStationClient
    /// 登录任务由客户端持有,调用方取消后还会继续,可能比连接器活得久;关掉后只拒绝新请求,不会让它撞上失效的会话。
    private let session: SourceRequestSession
    private let audioCacheDirectory: URL
    private let usesQuickConnect: Bool
    private var connected = false
    /// Route generation on which the session was last proven.
    private var verifiedRouteGeneration: UInt64?
    /// 这台服务器的 `method=stream` 不认 Range。连接器存活期间不再逐段试探。
    private var rangeRequestsUnsupported = false
    /// 整曲下载按路径单飞:并发的分段读取与离线下载共用同一次传输。任务不随
    /// 某一个等待方取消,播放层 30 秒的分段超时之后重试还能接着等它。
    private var completeFileDownloads: [String: (token: UUID, task: Task<URL, Error>)] = [:]
    /// 上一次完整走查读到的歌曲评分(目录曲目 id → 0…5),扫描提交后由评分同步取走(#172)。
    private var observedServerRatings: [String: Int] = [:]

    /// - Parameters:
    ///   - source: 已经投影到某条路由的音乐源;QuickConnect 模式下 `host` 是 QuickConnect ID。
    ///   - deviceName: 非空时随登录申请受信设备令牌(与群晖直连「记住此设备」同一做法)。
    init(
        source: MusicSource,
        password: String,
        deviceName: String?,
        transport: SynologyAudioStationRequestTransport? = nil,
        quickConnectResolver: SynologyAudioStationClient.QuickConnectResolver? = nil
    ) {
        sourceID = source.id
        usesQuickConnect = source.effectiveSynologyConnectionMode == .quickConnect
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        configuration.httpMaximumConnectionsPerHost = 4
        // 只靠 `_sid` 认证,不让 Cookie 或系统凭据掺进来。
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = SourceRequestSession(URLSession(configuration: configuration, delegate: SmartSSLDelegate(
            redirectPolicy: .sameEndpoint,
            alternateServerTrustHostname: source.alternateTLSValidationHostname,
            alternateServerTrustEndpoint: NetworkEndpointIdentity(
                scheme: source.useSsl ? "https" : "http",
                host: source.host ?? "",
                port: source.port
            )
        ), delegateQueue: nil))
        self.session = session
        var loginSource = source
        // 没勾「记住此设备」时不带旧令牌,与群晖直连的登录参数一致。
        if deviceName == nil { loginSource.deviceId = nil }
        client = SynologyAudioStationClient(
            source: loginSource,
            credential: SourceCredential(username: source.username ?? "", password: password),
            deviceName: deviceName,
            transport: transport ?? SynologyAudioStationRequestTransport(
                data: { try await TrustedHTTPTransport.data(for: $0, session: session) },
                download: { try await TrustedHTTPTransport.download(for: $0, session: session) }
            ),
            quickConnectResolver: quickConnectResolver
        )
        audioCacheDirectory = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("primuse_audio_cache", isDirectory: true)
            .appendingPathComponent(source.id, isDirectory: true)
            .appendingPathComponent(MusicSourceSecurityRevision.cacheNamespace(for: source.id), isDirectory: true)
    }

    deinit { session.invalidateAndCancel() }

    // MARK: - 连接

    func prepareDiagnosticConnection() async throws {
        try await client.prepareConnection()
    }

    /// 登录并确认这个账号能用 Audio Station。`info()` 会在需要时自动登录;
    /// 没有权限时 DSM 在登录(402)或这一步(105)就会说出来。
    func connect() async throws {
        let routeGeneration = await SourceConnectionRuntime.shared.routeGeneration()
        // After a network change the session must prove this route again;
        // `info()` is the same small request that signs in.
        guard !connected || SourceSessionRouteValidation.needsRevalidation(
            verifiedGeneration: verifiedRouteGeneration,
            currentGeneration: routeGeneration
        ) else { return }
        do {
            _ = try await perform { try await $0.info() }
            connected = true
            verifiedRouteGeneration = routeGeneration
            #if !os(tvOS)
            await MainActor.run { SourceAuthAlert.clear(sourceID: sourceID) }
            #endif
        } catch {
            #if !os(tvOS)
            // 只有账号密码能靠重新输入解决;两步验证要走「重新登录」,不在这里弹。
            if let failure = error as? SynologyAudioStationError,
               failure.requiresCredentialPrompt || failure == .missingCredential {
                let message = failure.localizedDescription
                await MainActor.run { SourceAuthAlert.report(sourceID: sourceID, message: message) }
            }
            #endif
            throw error
        }
    }

    /// 两步验证入口:带验证码显式登录,确认 Audio Station 权限后返回 DSM 发的受信设备令牌。
    func signIn(otp: String?) async throws -> String? {
        let login = try await client.login(otp: otp)
        _ = try await perform { try await $0.info() }
        connected = true
        verifiedRouteGeneration = await SourceConnectionRuntime.shared.routeGeneration()
        return login.deviceID
    }

    func disconnect() async {
        connected = false
        for download in completeFileDownloads.values { download.task.cancel() }
        completeFileDownloads.removeAll()
        await client.invalidateSession()
    }

    /// QuickConnect 解析出的路线会随网络变化失效。连接层面的失败后丢掉会话与
    /// 已解析的路线,下一次请求重新解析,而不是一直打向旧地址。
    private func perform<Value: Sendable>(
        _ operation: @Sendable (SynologyAudioStationClient) async throws -> Value
    ) async throws -> Value {
        do {
            return try await operation(client)
        } catch let error as URLError where usesQuickConnect && Self.routeLossCodes.contains(error.code) {
            connected = false
            await client.invalidateSession()
            throw error
        }
    }

    private static let routeLossCodes: Set<URLError.Code> = [
        .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .networkConnectionLost,
        .notConnectedToInternet, .timedOut, .secureConnectionFailed,
    ]

    // MARK: - 曲库

    func diagnosticLibraryItemCount() async throws -> Int {
        try await connect()
        // The synthetic directory root does not verify song-read permission.
        return try await perform { try await $0.songPage(offset: 0, limit: 1).songs.count }
    }

    /// 整库源没有目录可选,给诊断一个代表整库的合成根。
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        try await connect()
        return [RemoteFileItem(name: "Audio Station", path: "/", isDirectory: true, size: 0, modifiedDate: nil)]
    }

    /// 客户端逐页校验总数与重复 id,任何一页对不上就以错误结束 —— 扫描管线见到
    /// 错误不会提交快照,已有的歌不会因为一次残缺的遍历被删掉。
    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        try await connect()
        let catalog = await client.songs()
        let sourceID = sourceID
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    // 评分只在整轮走完时交出去:半截的走查不能当成「其余都没评分」。
                    var ratings: [String: Int] = [:]
                    for try await track in catalog {
                        try Task.checkCancellation()
                        // 认不出格式的条目没法播放,跳过而不是让整轮扫描失败。
                        guard let song = track.makeSong(sourceID: sourceID) else { continue }
                        if track.isCatalogSong, let rating = track.rawRating {
                            ratings[track.id] = min(max(rating, 0), 5)
                        }
                        continuation.yield(ConnectorScannedSong(
                            song: song,
                            displayName: song.title,
                            titleMetadataInspected: track.hasUsableTitle,
                            folderLocation: Self.folderLocation(for: track.folderPlacement)
                        ))
                    }
                    await self.replaceObservedServerRatings(ratings)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }

    private static func folderLocation(
        for placement: SynologyAudioStationFolderPlacement
    ) -> ConnectorLibraryFolderLocation {
        let fallback = [("artist", placement.artistName), ("album", placement.albumName)]
            .compactMap { kind, name -> ConnectorLibraryFolderComponent? in
                guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return ConnectorLibraryFolderComponent(
                    stableID: "\(kind):\(ConnectorLibraryFolderHierarchy.stableNameIdentity(name))",
                    displayName: name
                )
            }
        return ConnectorLibraryFolderHierarchy.location(
            rootStableID: "synology-audiostation:catalog",
            rootDisplayName: "Audio Station",
            providerFilePath: placement.providerFilePath,
            declaredLibraryRoots: placement.libraryRoot.map { [$0] } ?? [],
            fallbackComponents: fallback
        )
    }

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        let songs = try await scanSongs(from: path)
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    for try await item in songs {
                        try Task.checkCancellation()
                        continuation.yield(RemoteFileItem(
                            name: item.displayName,
                            path: item.song.filePath,
                            isDirectory: false,
                            size: item.song.fileSize,
                            modifiedDate: item.song.lastModified,
                            revision: item.song.revision
                        ))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }

    // MARK: - 播放

    /// 交给播放层的链接带当前 `_sid`。先用一次轻量请求确认会话还有效(过期时
    /// 客户端会自动重登),免得交出一个播放器那边才发现已失效的链接。虚拟音轨
    /// 由客户端自动转成 mp3;它在曲库里没有文件大小,播放层本来就不会按大小 Range,
    /// 而是按长度未知的 MP3 边下边解(`StreamingDownloadDecoder`),不等整首转完才出声。
    func streamingURL(for path: String) async throws -> URL? {
        let id = try Self.songID(from: path)
        if connected {
            _ = try await perform { try await $0.info() }
        } else {
            try await connect()
        }
        return try await perform { try await $0.streamURL(id: id) }
    }

    func imageURL(for path: String) async throws -> URL? { nil }

    func localURL(for path: String) async throws -> URL {
        let id = try Self.songID(from: path)
        let target = audioCacheDirectory.appendingPathComponent(
            CacheFileNamePolicy.make(path: path, preferredExtension: (path as NSString).pathExtension)
        )
        if FileManager.default.fileExists(atPath: target.path) { return target }
        let download: Task<URL, Error>
        if let pending = completeFileDownloads[path] {
            download = pending.task
        } else {
            let token = UUID()
            download = Task {
                try await self.materializeCompleteFile(path: path, id: id, target: target, token: token)
            }
            completeFileDownloads[path] = (token, download)
        }
        return try await Self.awaitCompleteFile(download)
    }

    private func materializeCompleteFile(path: String, id: String, target: URL, token: UUID) async throws -> URL {
        defer {
            if completeFileDownloads[path]?.token == token { completeFileDownloads[path] = nil }
        }
        let temporary = SynologyAudioStationAPI.isVirtualTrackID(id)
            ? try await Self.downloadTranscodedTrack(id: id, client: client, session: session)
            : try await client.downloadOriginal(id: id)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: audioCacheDirectory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.moveItem(at: temporary, to: target)
        }
        return target
    }

    /// 等整曲下载,但调用方被取消时立刻返回:下载本身不停,下一次读取接着等它。
    /// 直接 `await task.value` 不响应取消,会把播放层的跳歌卡到下载结束。
    private static func awaitCompleteFile(_ task: Task<URL, Error>) async throws -> URL {
        let race = CancellableResultRace<URL>()
        let observer = Task {
            do {
                let file = try await task.value
                race.resolve(.success(file))
            } catch {
                race.resolve(.failure(error))
            }
        }
        defer { observer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
            }
        } onCancel: {
            race.cancel()
        }
    }

    /// 虚拟音轨只能拿服务端现转的 mp3。会话失效时 DSM 回的是 HTTP 200 + JSON
    /// 错误体,认出来就重登一次再取。
    private static func downloadTranscodedTrack(
        id: String,
        client: SynologyAudioStationClient,
        session: SourceRequestSession
    ) async throws -> URL {
        for attempt in 0...1 {
            let url = try await client.streamURL(id: id)
            var request = URLRequest(url: url)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let (file, response) = try await TrustedHTTPTransport.download(for: request, session: session)
            do {
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else {
                    throw SynologyAudioStationError.invalidResponse
                }
                let size = (try file.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
                if size <= 64 * 1_024,
                   let failure = SynologyAudioStationAPI.failureEnvelope(
                    in: try Data(contentsOf: file),
                    response: http
                   ) {
                    if attempt == 0, SynologyAudioStationAPI.renewsSession(after: failure.code) {
                        try? FileManager.default.removeItem(at: file)
                        await client.invalidateSession()
                        continue
                    }
                    throw SynologyAudioStationAPI.error(
                        for: failure,
                        call: SynologyAudioStationAPI.streamCall(id: id, transcode: nil)
                    )
                }
                let mime = http.mimeType?.lowercased() ?? ""
                guard http.statusCode == 200, size > 0,
                      !mime.contains("json"), !mime.contains("html"), !mime.hasPrefix("text/") else {
                    throw (200...299).contains(http.statusCode)
                        ? SynologyAudioStationError.invalidResponse
                        : SynologyAudioStationError.badServerResponse(http.statusCode)
                }
                return file
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        }
        throw SynologyAudioStationError.invalidResponse
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        let file = try await localURL(for: path)
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    let handle = try FileHandle(forReadingFrom: file)
                    defer { try? handle.close() }
                    while true {
                        try Task.checkCancellation()
                        let data = try handle.read(upToCount: 64 * 1_024) ?? Data()
                        if data.isEmpty { break }
                        continuation.yield(data)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }

    /// 原始流的一段。服务端不认 Range 时(回 200,或者整份文件超过了传输上限)
    /// 降级为整曲下载一次再从本地切片,而不是让播放或离线失败。
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        let id = try Self.songID(from: path)
        guard length > 0 else { return Data() }
        if rangeRequestsUnsupported || SynologyAudioStationAPI.isVirtualTrackID(id) {
            // 预取只要一小段:不支持 Range 时整曲下载就不是预取了。
            if SpeculativeRangeRead.isActive { throw SpeculativeRangeReadError.rangeUnsupported }
            return try await rangeFromCompleteFile(path: path, offset: offset, length: length)
        }
        do {
            return try await perform { try await $0.fetchRange(id: id, offset: offset, length: length) }
        } catch let error where Self.indicatesRangeUnsupported(error, requestedLength: length) {
            if !rangeRequestsUnsupported {
                rangeRequestsUnsupported = true
                plog("⚠️ Audio Station stream ignored Range source=\(sourceID.prefix(8)); falling back to complete downloads")
            }
            if SpeculativeRangeRead.isActive { throw SpeculativeRangeReadError.rangeUnsupported }
            return try await rangeFromCompleteFile(path: path, offset: offset, length: length)
        }
    }

    private static func indicatesRangeUnsupported(_ error: Error, requestedLength: Int64) -> Bool {
        if let failure = error as? SynologyAudioStationError {
            return failure == .rangeNotSupported || failure == .transcodeRequired
        }
        // 忽略 Range 的服务端回的是整份文件,超过传输上限(20 MB)时在这里被截住。
        // 只有请求的窗口远小于上限时,超限才说明对方没按 Range 回。
        return (error as? URLError)?.code == .dataLengthExceedsMaximum
            && requestedLength <= 8 * 1_024 * 1_024
    }

    private func rangeFromCompleteFile(path: String, offset: Int64, length: Int64) async throws -> Data {
        let file = try await localURL(for: path)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let fileSize = Int64((try file.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0)
        let start: Int64
        if offset < 0 {
            start = max(0, fileSize + offset)
        } else {
            guard SafeByteRange.exclusiveEnd(offset: offset, length: length) != nil else { return Data() }
            start = offset
        }
        guard start < fileSize else { return Data() }
        try handle.seek(toOffset: UInt64(start))
        return try handle.read(upToCount: Int(clamping: min(length, fileSize - start))) ?? Data()
    }

    // MARK: - 封面

    /// 只认扫描时写进 `coverArtFileName` 的引用;没有封面时返回 nil,由刮削接手。
    func fetchArtworkData(
        for reference: String,
        maximumBytes: Int,
        purpose: ArtworkFetchPurpose
    ) async throws -> Data? {
        guard maximumBytes > 0, SynologyAudioStationCoverReference(rawValue: reference) != nil else {
            return nil
        }
        return try await perform { try await $0.artwork(reference: reference, maxBytes: maximumBytes) }
    }

    // MARK: - 歌词

    func fetchServerLyrics(for path: String) async -> String? {
        guard case .content(let text) = await readServerLyrics(for: path) else { return nil }
        return text
    }

    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        guard let id = try? Self.songID(from: path) else { return .unavailable }
        do {
            return try await perform { try await $0.lyrics(id: id) }
                .map(ServerLyricsReadResult.content) ?? .absent
        } catch let error as SynologyAudioStationError {
            // 套件没有歌词接口时服务端永远给不出歌词,如实说「没有」。
            switch error {
            case .apiNotFound, .unsupportedVersion: return .absent
            default: return .unavailable
            }
        } catch {
            return .unavailable
        }
    }

    // MARK: - 歌单

    /// 只读镜像:个人与共享歌单(客户端已滤掉系统内部歌单),智能歌单也照样镜像。
    /// 镜像 id 与曲目筛选是和电视端共用的 `SynologyAudioStationPlaylistMirrorSnapshot`。
    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists(progress: { _ in })
    }

    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await connect()
        let snapshot = try await SynologyAudioStationPlaylistMirrorSnapshot.collect(
            index: { try await self.perform { try await $0.playlistIndex() } },
            tracks: { id in try await self.perform { try await $0.playlistTracks(id: id) } },
            onPlaylist: { await progress(ServerPlaylist($0)) }
        )
        return ServerPlaylistSnapshot(snapshot)
    }

    /// 往个人或共享歌单末尾加歌(`updatesongs`, offset -1)。镜像 id 是服务端 id 的摘要,
    /// 先从歌单列表里找回服务端 id;智能歌单不能加。已在歌单里的由服务端跳过,
    /// 加完再读一次,每首都在才算成功。
    func appendToServerPlaylist(id: String, itemIDs: [String]) async throws -> ServerPlaylist {
        try await connect()
        let listed = try await perform { try await $0.playlists() }
        guard let playlist = listed.first(where: {
            SynologyAudioStationPlaylistMirrorSnapshot.mirrorID(for: $0.id) == id
        }) else {
            throw SourceError.connectionFailed("Audio Station playlist not found")
        }
        guard !SynologyAudioStationAPI.isSmartPlaylistID(playlist.id) else {
            throw ServerPlaylistAppendError.readOnly
        }
        var seen = Set<String>()
        let songIDs = itemIDs.filter { SynologyAudioStationAPI.isCatalogSongID($0) && seen.insert($0).inserted }
        if !songIDs.isEmpty {
            var offset = 0
            while offset < songIDs.count {
                try Task.checkCancellation()
                let chunk = Array(songIDs[offset..<min(offset + 100, songIDs.count)])
                do {
                    try await perform { try await $0.appendToPlaylist(id: playlist.id, songIDs: chunk) }
                } catch SynologyAudioStationError.operationNotPermitted {
                    throw ServerPlaylistAppendError.readOnly
                }
                offset += chunk.count
            }
        }
        let tracks = try await perform { try await $0.playlistTracks(id: playlist.id) }
        let trackIDs = tracks.compactMap(\.externalID).filter { !$0.isEmpty }
        guard Set(trackIDs).isSuperset(of: songIDs) else { throw ServerPlaylistAppendError.notConfirmed }
        return ServerPlaylist(id: id, name: playlist.name, trackIDs: trackIDs, tracks: tracks, reportedTrackCount: trackIDs.count)
    }

    /// 新建个人歌单(`create`)。返回的 id 和同步时一样是服务端 id 的摘要, 加歌时照样能找回来。
    func createServerPlaylist(named name: String) async throws -> ServerPlaylist {
        try await connect()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverID: String
        do {
            serverID = try await perform { try await $0.createPlaylist(name: trimmed) }
        } catch SynologyAudioStationError.operationNotPermitted {
            throw ServerPlaylistAppendError.readOnly
        }
        return ServerPlaylist(
            id: SynologyAudioStationPlaylistMirrorSnapshot.mirrorID(for: serverID),
            name: trimmed,
            trackIDs: [],
            reportedTrackCount: 0
        )
    }

    // MARK: - 电台

    /// 「INTERNET 广播」里收藏的、自己添加的,以及 SHOUTcast 各流派的台,按服务端的文件夹
    /// 归类。播放直连电台自己的地址,不经 NAS 转发:镜像里不带 `_sid`,NAS 不在线也能听。
    /// SHOUTcast 的地址是 `.pls` 包装,几千个台不在同步时逐个去拆,播放时再拆。
    func fetchServerRadioStations() async throws -> ServerRadioStationSnapshot? {
        try await connect()
        let mirrors: [SynologyAudioStationRadioMirror]
        do {
            mirrors = try await perform { try await $0.radioMirrors() }
        } catch let error as SynologyAudioStationError {
            switch error {
            // 套件没有电台接口:能力缺失,已有镜像原样保留。
            case .apiNotFound, .unsupportedVersion: return nil
            default: throw error
            }
        }
        return ServerRadioStationSnapshot(
            stations: mirrors.map { mirror in
                ServerRadioStation(
                    id: mirror.id,
                    name: mirror.name,
                    streamURL: mirror.url,
                    streamFormat: URL(string: mirror.url).map { RadioStreamFormat.inferred(from: $0) } ?? .automatic,
                    serverFolderName: Self.radioFolderName(mirror.folder)
                )
            },
            serverFolderNames: [Self.radioFolderName(.favorite), Self.radioFolderName(.userDefined)]
        )
    }

    private static func radioFolderName(_ folder: SynologyAudioStationRadioFolder) -> String {
        switch folder {
        case .favorite: String(localized: "audio_station_radio_folder_favorite")
        case .userDefined: String(localized: "audio_station_radio_folder_user_defined")
        case .genre(let name): name
        }
    }

    // MARK: - 评分

    /// nil 表示没评分(服务端的 0)。
    func fetchServerRating(itemID: String) async throws -> Int? {
        guard SynologyAudioStationAPI.isCatalogSongID(itemID) else { throw SourceError.fileNotFound(itemID) }
        return try await perform { try await $0.rating(id: itemID) }
    }

    /// 写 1–5,nil 清除;客户端写完读回,返回服务端确认的值。
    func setServerRating(itemID: String, rating: Int?) async throws -> Int? {
        guard SynologyAudioStationAPI.isCatalogSongID(itemID) else { throw SourceError.fileNotFound(itemID) }
        return try await perform { try await $0.setRating(id: itemID, rating: rating) }
    }

    // MARK: - 文件标签写回

    func writeScrapedMetadata(original: Song, updated: Song, coverData: Data?, lyricsLines: [LyricLine]?, lyricsContent: String?) async -> MediaServerWritebackResult {
        let changed = TagMetadataWritebackField.changedFields(from: original, to: updated, includesCover: coverData?.isEmpty == false)
        let id = SynologyAudioStationAPI.songID(fromTrackPath: original.filePath)
        let supported = id.map { !SynologyAudioStationAPI.isVirtualTrackID($0) } == true
            && !original.isCueTrack && !original.isStreamDescriptor
            && ["mp3", "m4a", "m4b", "ogg", "flac", "aif", "aiff"].contains((original.filePath as NSString).pathExtension.lowercased())
        let writable = supported ? changed.intersection(TagMetadataWritebackField.metadataFields) : []
        let unsupported = changed.subtracting(writable)
        let detail = String(localized: "metadata_writeback_error_unsupported")
        var result = MediaServerWritebackResult()
        result.fieldResults = unsupported.map { .init(field: $0, disposition: .unsupported(detail)) }
        if !unsupported.isEmpty || lyricsLines != nil || lyricsContent != nil { result.unsupported.append(detail) }
        guard let id, !writable.isEmpty else { return result }
        let mapping: [TagMetadataWritebackField: (key: String, value: String)] = [
            .title: ("title", updated.title), .artist: ("artist", updated.artistName ?? ""),
            .album: ("album", updated.albumTitle ?? ""), .genre: ("genre", updated.genre ?? ""),
            .year: ("year", updated.year.map(String.init) ?? "0"),
            .trackNumber: ("track", updated.trackNumber.map(String.init) ?? "0"),
            .discNumber: ("disc", updated.discNumber.map(String.init) ?? "0"),
        ]
        let values = Dictionary(uniqueKeysWithValues: writable.compactMap { mapping[$0] }.map { ($0.key, $0.value) })
        // apply 可能已成功而回读失败；两种结果都必须淘汰旧音频字节。
        defer { invalidateTagAudioCache(path: original.filePath) }
        do {
            let confirmed = try await perform { try await $0.setTags(id: id, values: values) }
            let failure = SynologyAudioStationError.invalidResponse.localizedDescription
            for field in writable {
                guard let expected = mapping[field] else { continue }
                let matched = confirmed[expected.key] == expected.value
                result.fieldResults.append(.init(field: field, disposition: matched ? .written : .failed(failure)))
                if matched { result.metadataWritten = true }
                else if !result.errors.contains(failure) { result.errors.append(failure) }
            }
        } catch {
            let message = error.localizedDescription
            result.errors.append(message)
            result.fieldResults += writable.map { .init(field: $0, disposition: .failed(message)) }
        }
        return result
    }

    func removeLyrics(for song: Song) async -> MediaServerWritebackResult {
        MediaServerWritebackResult(unsupported: [String(localized: "metadata_writeback_error_unsupported")])
    }

    private func invalidateTagAudioCache(path: String) {
        completeFileDownloads.removeValue(forKey: path)?.task.cancel()
        let cache = audioCacheDirectory.appendingPathComponent(
            CacheFileNamePolicy.make(path: path, preferredExtension: (path as NSString).pathExtension)
        )
        try? FileManager.default.removeItem(at: cache)
    }

    // MARK: - 工具

    private static func songID(from path: String) throws -> String {
        guard let id = SynologyAudioStationAPI.songID(fromTrackPath: path) else {
            throw SourceError.fileNotFound(path)
        }
        return id
    }
}

extension SynologyAudioStationSource: ServerCatalogChangeDetectingConnector {
    /// The catalogue total from a one-row page. It sees rows arriving or
    /// leaving; an edited tag waits for the next scan.
    func fetchServerCatalogScanStatus(changedSince: Date?) async throws -> ServerCatalogScanStatus {
        try await connect()
        let total = try await perform { try await $0.songPage(offset: 0, limit: 1).total }
        return ServerCatalogScanStatus(
            isScanning: false,
            itemCount: Int64(total),
            lastCompletedScanAt: nil
        )
    }
}

extension SynologyAudioStationSource: CatalogDriftReportingConnector {
    func takeCatalogDriftObservation() async -> Bool {
        await client.takeCatalogDriftObservation()
    }
}

extension SynologyAudioStationSource: ServerRatingObservingConnector {
    fileprivate func replaceObservedServerRatings(_ ratings: [String: Int]) {
        observedServerRatings = ratings
    }

    func takeObservedServerRatings() -> [String: Int] {
        defer { observedServerRatings.removeAll(keepingCapacity: false) }
        return observedServerRatings
    }
}

extension SynologyAudioStationSource: ServerSongSearchingConnector {
    func searchServerSongs(query: String, limit: Int) async throws -> [Song] {
        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else { return [] }
        let capped = max(1, min(limit, 5_000))
        try await connect()
        let tracks = try await perform { try await $0.searchSongs(keyword: trimmed, limit: capped) }
        var seen = Set<String>()
        return tracks.compactMap { track -> Song? in
            guard seen.insert(track.id).inserted else { return nil }
            return track.makeSong(sourceID: sourceID)
        }
    }
}

extension SynologyAudioStationSource: ServerSongPathProvidingConnector {
    func fetchServerFilePath(for path: String) async throws -> String? {
        guard let id = SynologyAudioStationAPI.songID(fromTrackPath: path) else { return nil }
        try await connect()
        return try await perform { try await $0.songPath(id: id) }
    }
}
